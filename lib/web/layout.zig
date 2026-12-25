//! Layout: CSS 2.1's visual formatting model over the DOM and its
//! computed styles — the box tree (block and inline boxes, text runs,
//! anonymous blocks around inline runs, list markers), block formatting
//! (widths from the containing block, `auto` margins, margin collapsing
//! between siblings and through parents, floats with `clear`, block
//! formatting context roots, shrink-to-fit from intrinsic widths),
//! inline formatting (white-space processing, line boxes filled
//! greedily at the break opportunities a Latin/CJK text has, inline
//! boxes with their padding and borders across lines, atomic inlines,
//! vertical alignment on the line, `text-align` including `justify`,
//! `text-indent`, quirks mode's line heights), relative and absolute
//! positioning, flexbox (Level 1) and tables (CSS 2.1 §17's auto
//! layout: anonymous parts, spans, percentage columns). Replaced
//! elements (pictures, inline `<svg>`, controls) size by their ratio on
//! every path. Text is measured through `Fonts`, an interface the page
//! domain implements over its typefaces and a test over fixed cells,
//! so the whole engine runs on the host. Coordinates are document
//! pixels as `f64`; the painter rounds.
//!
//! Grid (Level 1's core) lays out too, and multi-column layout (laid
//! out in one strip, then moved into balanced columns: see
//! `layoutMulticol`).
//!
//! Not built (the arc's stage 9): subgrid, `position: sticky` beyond
//! relative, merged collapsed table borders, bidi (shaping is joined:
//! `Fonts.stops`, `wordItems`, `Fonts.extent`),
//! hyphenation, `overflow: scroll` scrolling inside a box.
const std = @import("std");
const sorted = @import("sorted.zig");
const store = @import("store.zig");
const dom = @import("dom.zig");
const style = @import("style.zig");
const invalidate = @import("invalidate.zig");
const ui = @import("../ui.zig");
const bidi = @import("../bidi.zig");
const textrun = @import("../textrun.zig");
const script = @import("../script.zig");

pub const Error = error{OutOfMemory};
pub const Document = dom.Document;
pub const NodeId = dom.NodeId;
const Computed = style.Computed;

// ---------------------------------------------------------------- fonts

pub const Font = struct {
    size: f64,
    weight: u16 = 400,
    italic: bool = false,
    monospace: bool = false,
    serif: bool = false,
    /// The computed `font-family` list, first choice first: a provider
    /// with faces of its own (`@font-face`) picks by name.
    families: []const []const u8 = &.{},
    /// How opaque the text draws (the colour's alpha, 0-255): what a
    /// glyph covers is blended by this much. A measure ignores it.
    alpha: u8 = 255,
    /// The content language (the inherited `lang` attribute), which picks
    /// a face's OpenType language system (Marathi's forms of its letters
    /// in a Devanagari face). Part of what a shaped run is cached by.
    lang: []const u8 = "",
    /// The run reads right to left (its bidi level is odd): it is shaped
    /// as such, drawn from its last character at the left, and its stops
    /// fall (`Fonts.stops`). Inline layout cuts text at level changes, so
    /// a string handed over with one font is one direction.
    rtl: bool = false,
};

/// A picture the page has for an element: its pixels, RGBA rows of `w`.
/// `density` is its pixels per CSS pixel: 1 for a PNG or JPEG, the zoom
/// for an SVG the page rasterized at it (so it paints pixel for pixel).
/// `size`, when given, is its size in CSS pixels at zoom 1 whatever its
/// pixels are: a picture kept at the size it is drawn, or let go and
/// standing in as one transparent pixel, lays out as the file would.
pub const Bitmap = struct { w: u32, h: u32, rgba: []const u8, density: f64 = 1, size: ?[2]f64 = null };

/// What layout (and paint) ask of images: the picture for a node, if
/// the host has decoded one. An `img` without one is sized by its
/// attributes or a placeholder.
pub const Images = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get: *const fn (ctx: *anyopaque, node: NodeId) ?Bitmap,
        /// A `background-image` url as written, and the URL of the sheet
        /// that declared it (null: the page's).
        background: ?*const fn (ctx: *anyopaque, url: []const u8, base: ?[]const u8) ?Bitmap = null,
    };

    pub fn get(i: Images, node: NodeId) ?Bitmap {
        return i.vtable.get(i.ctx, node);
    }

    pub fn background(i: Images, url: []const u8, base: ?[]const u8) ?Bitmap {
        const f = i.vtable.background orelse return null;
        return f(i.ctx, url, base);
    }
};

pub const FontMetrics = struct {
    /// Above and below the baseline, px.
    ascent: f64,
    descent: f64,
};

/// What layout asks of text: the advance of a run, the metrics of a
/// font, and painting a run with its baseline at a point.
pub const Fonts = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        advance: *const fn (ctx: *anyopaque, font: Font, text: []const u8) f64,
        metrics: *const fn (ctx: *anyopaque, font: Font) FontMetrics,
        draw: *const fn (ctx: *anyopaque, canvas: *const ui.Canvas, font: Font, x: f64, baseline: f64, text: []const u8, color: u32) void,
        /// The cluster stops of `text` (`textrun.Stop`: offset and x from
        /// 0 to text.len), from the whole text as shaped. Null: one per
        /// code point at the prefix's advance (`codePointStops`).
        stops: ?*const fn (ctx: *anyopaque, font: Font, text: []const u8, out: []textrun.Stop) []textrun.Stop = null,
        /// How far the faces `text` is set in reach (a fallback face can
        /// be taller than the font's own). Null: `metrics`.
        extent: ?*const fn (ctx: *anyopaque, font: Font, text: []const u8) FontMetrics = null,
    };

    pub fn advance(f: Fonts, font: Font, text: []const u8) f64 {
        return f.vtable.advance(f.ctx, font, text);
    }
    pub fn metrics(f: Fonts, font: Font) FontMetrics {
        return f.vtable.metrics(f.ctx, font);
    }
    pub fn draw(f: Fonts, canvas: *const ui.Canvas, font: Font, x: f64, baseline: f64, text: []const u8, color: u32) void {
        f.vtable.draw(f.ctx, canvas, font, x, baseline, text, color);
    }
    /// Where a caret may rest in `text` and at what x, a cluster at a
    /// time (`textrun.Stops` answers the questions: x of an offset, the
    /// offset at an x, the next and previous cluster). `out` holds
    /// `text.len + 1` stops at most; a shorter `out` stops early.
    pub fn stops(f: Fonts, font: Font, text: []const u8, out: []textrun.Stop) textrun.Stops {
        if (f.vtable.stops) |s| return .{ .list = s(f.ctx, font, text, out) };
        const M = struct {
            fonts: Fonts,
            font: Font,
            fn w(m: @This(), prefix: []const u8) f32 {
                return @floatCast(m.fonts.advance(m.font, prefix));
            }
        };
        const list = textrun.codePointStops(text, M{ .fonts = f, .font = font }, M.w, out);
        // Right to left: each code point's stop is its right edge.
        if (font.rtl and list.len > 0) {
            const total = list[list.len - 1].x;
            for (list) |*st| st.x = total - st.x;
        }
        return .{ .list = list };
    }
    pub fn extent(f: Fonts, font: Font, text: []const u8) FontMetrics {
        if (f.vtable.extent) |e| return e(f.ctx, font, text);
        return f.metrics(font);
    }
};

/// The test fonts: every code point a cell half the font size wide and
/// the font size tall, painted as a solid block inset by one pixel, so
/// a reftest is deterministic and a difference is a difference of
/// layout. Bold widens nothing; italic slants nothing.
pub const FixedFonts = struct {
    pub fn fonts(self: *FixedFonts) Fonts {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    /// The Ahem face (`font-family: Ahem`, WPT's test font): every glyph
    /// a square the font size wide and tall — ascent 0.8, descent 0.2 —
    /// `X` and the rest solid, a space blank, `p` the descender part
    /// alone, `É` the ascender part alone.
    fn isAhem(font: Font) bool {
        for (font.families) |f| {
            if (std.ascii.eqlIgnoreCase(f, "ahem")) return true;
            break;
        }
        return false;
    }

    fn cellW(font: Font) f64 {
        if (isAhem(font)) return @max(1, @round(font.size));
        return @max(1, @round(font.size / 2));
    }

    fn adv(_: *anyopaque, font: Font, text: []const u8) f64 {
        var n: f64 = 0;
        var i: usize = 0;
        while (i < text.len) : (i += ui.typeface.utf8Len(text[i])) n += 1;
        return n * cellW(font);
    }

    fn met(_: *anyopaque, font: Font) FontMetrics {
        return .{ .ascent = @round(font.size * 0.8), .descent = @round(font.size * 0.2) };
    }

    /// A glyph's cell, cut by the canvas's top and left edges as a face's
    /// glyph is. Until 2026-12-19 a cell starting above or left of the
    /// canvas was skipped whole, so a band painted into a layer that
    /// starts inside a line (the layer's own canvas) lost the line's
    /// glyphs that a whole paint drew — a difference the test font made
    /// and the faces do not.
    fn cell(canvas: *const ui.Canvas, x: f64, y: f64, w: f64, h: f64, color: u32) void {
        const x0 = @max(0, x);
        const y0 = @max(0, y);
        const x1 = x + w;
        const y1 = y + h;
        if (x1 <= x0 or y1 <= y0) return;
        canvas.fillRect(@intFromFloat(x0), @intFromFloat(y0), @intFromFloat(x1 - x0), @intFromFloat(y1 - y0), color);
    }

    fn drw(_: *anyopaque, canvas: *const ui.Canvas, font: Font, x: f64, baseline: f64, text: []const u8, color: u32) void {
        // Cells are solid: half opaque or more draws.
        if (font.alpha < 128) return;
        const cw = cellW(font);
        const asc = @round(font.size * 0.8);
        const top = baseline - asc;
        const h = @round(font.size);
        var i: usize = 0;
        var col: f64 = 0;
        while (i < text.len) : (col += 1) {
            const n = ui.typeface.utf8Len(text[i]);
            const cp = std.unicode.utf8Decode(text[i..@min(i + n, text.len)]) catch 0;
            i += n;
            if (cp == ' ' or cp == 0xa0) continue; // a space, breaking or not, is blank
            // Right to left: the first code point in the rightmost cell.
            const px = if (font.rtl) x + (adv(undefined, font, text) / cw - 1 - col) * cw else x + col * cw;
            if (isAhem(font)) {
                // Exact squares, no inset: the glyph is the box.
                const y0: f64 = if (cp == 'p') baseline else top;
                const gh: f64 = if (cp == 'p') h - asc else if (cp == 0xc9) asc else h;
                cell(canvas, @round(px), @round(y0), cw, gh, color);
                continue;
            }
            if (cw < 3 or h < 3) continue;
            cell(canvas, @round(px + 1), @round(top + 1), cw - 2, h - 2, color);
        }
    }

    const vtable: Fonts.VTable = .{ .advance = adv, .metrics = met, .draw = drw };
};

pub fn fontOf(c: *const Computed) Font {
    var mono = false;
    var serif = false;
    for (c.font_family) |f| {
        if (std.ascii.eqlIgnoreCase(f, "monospace")) mono = true;
        if (std.ascii.eqlIgnoreCase(f, "serif")) serif = true;
        break;
    }
    return .{ .size = c.font_size, .weight = c.font_weight, .italic = c.font_style != .normal, .monospace = mono, .serif = serif, .families = c.font_family, .lang = c.lang };
}

// ------------------------------------------------------------- the tree

pub const Kind = enum { root, block, anon_block, inline_box, inline_block, text, br, marker };

pub const BoxId = u32;

pub const Line = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    baseline: f64,
    /// Fragments in this line, indices into `Layout.fragments`.
    first_frag: u32,
    frag_count: u32,
};

pub const Fragment = struct {
    box: BoxId,
    kind: enum { text, inline_open, inline_close, inline_span, atomic, marker },
    /// Left behind by a subtree laid out again (a flex item measured,
    /// then sized): no line reaches it, and every scan of the list skips
    /// it. Removing it instead would shift the indexes every other
    /// line holds into this list (2026-09-18).
    dead: bool = false,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    baseline: f64,
    text: []const u8 = "",
    /// The bidi embedding level of a text fragment (`lib/bidi.zig`): odd
    /// reads right to left — drawn with `Font.rtl`, its stops falling.
    level: u8 = 0,
};

pub const Box = struct {
    kind: Kind,
    node: ?NodeId,
    style: *const Computed,
    children: std.ArrayList(BoxId) = .empty,
    parent: ?BoxId = null,
    text: []const u8 = "",
    marker_text: []const u8 = "",
    /// The border box, document coordinates.
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    /// How far relative positioning and `transform` moved the box from
    /// where the flow placed it: what follows in the flow ignores it.
    rel_dx: f64 = 0,
    rel_dy: f64 = 0,
    /// A scroll container's offset (the host keeps it across layouts
    /// and sets it after each): its content paints that much higher.
    scroll_top: f64 = 0,
    /// The same across (a scroll container's horizontal offset, the
    /// host's; CSS Overflow 3 §2.3).
    scroll_left: f64 = 0,
    /// Used margins, and the content box's inset from the border box.
    margin: [4]f64 = .{ 0, 0, 0, 0 },
    padding: [4]f64 = .{ 0, 0, 0, 0 },
    border: [4]f64 = .{ 0, 0, 0, 0 },
    /// Lines, when this box holds inline content.
    lines: std.ArrayList(Line) = .empty,
    laid_out: bool = false,
    /// Broken across the columns of a multicol container: its geometry
    /// above is the union of its fragments, which are its entries in
    /// `Layout.column_pieces` (`columnPieces`).
    col_split: bool = false,
    /// A multicol container: its column rows (for the rules) are its
    /// entries in `Layout.column_rows` (`columnRows`).
    multicol: bool = false,
    /// A `::before`/`::after` box or the text inside one (`node` null):
    /// it lays out and paints as any box, a hit on it is its originating
    /// element's, and find and selection pass its text by.
    generated: bool = false,
    /// A piece of an inline box that block-level children broke apart
    /// (CSS 2.1 §9.2.1.1, `splitInline`): the blocks hoisted out of it
    /// are still its content for geometry (`hoistedRect`).
    split: bool = false,
    /// A flex or grid item: it lays its contents out in a context of its
    /// own, so no margin collapses through it (`isBfcRoot`).
    item: bool = false,
    /// A flex item stretched to its line's cross size in a row: that
    /// content height, definite for its contents' percentages
    /// (css-flexbox-1 §9.4 step 11, `definiteContentH`).
    stretched_h: ?f64 = null,
    /// What this box's content brings to its layout besides its style and
    /// its children, hashed when it is built: a text run's text, a list
    /// item's marker, a replaced element's attributes and picture size, a
    /// cell's spans. The incremental layout compares it (`matchPrev`).
    key: u64 = 0,
    /// Its record in `Layout.entries` (`no_entry`: none): what the last
    /// keyed call that laid it out was given and left (`Entry`).
    entry: u32 = no_entry,

    pub fn contentX(b: *const Box) f64 {
        return b.x + b.border[3] + b.padding[3];
    }
    pub fn contentY(b: *const Box) f64 {
        return b.y + b.border[0] + b.padding[0];
    }
    pub fn contentW(b: *const Box) f64 {
        return b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
    }
    pub fn contentH(b: *const Box) f64 {
        return b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
    }
    pub fn isBlockLevel(b: *const Box) bool {
        return switch (b.kind) {
            .root, .block, .anon_block => true,
            else => false,
        };
    }
    /// Floated, unless absolutely positioned: then `float` is `none` in
    /// use (CSS 2.1 §9.7). A box both was laid out as a float in its
    /// line and again as an absolute, its lines twice over (found by the
    /// incremental layout's comparison, 2026-12-18).
    pub fn isFloat(b: *const Box) bool {
        return b.style.float != .none and b.kind != .text and b.style.position != .absolute and b.style.position != .fixed;
    }
    /// Positioned out of the flow: a text box never is, whatever
    /// position its parent's style (which it shares) says.
    pub fn isPositioned(b: *const Box) bool {
        return b.kind != .text and (b.style.position == .absolute or b.style.position == .fixed);
    }
    pub fn isOutOfFlow(b: *const Box) bool {
        return b.isFloat() or b.isPositioned();
    }
};

/// An absolutely positioned box and its containing block, laid out
/// after the flow and painted around it.
pub const Absolute = struct { box: BoxId, cb: BoxId, static: StaticPos = .{} };

/// Where an absolutely positioned box would have been in the flow — its
/// static position (CSS 2.1 §10.3.7, §10.6.4), which `left`/`right`
/// both `auto` (and `top`/`bottom`) put it at. Recorded by the layout
/// that skipped it, relative to the content box of the box whose flow
/// it was in (`anchor`), which is final by the time absolutes are laid
/// out: an offset, plus a share (`fx`, `fy`: 0, ½, 1) of the room the
/// box leaves in that content box, which is how a flex container
/// aligns it (Flexbox §4.1: as its sole item).
pub const StaticPos = struct { anchor: ?BoxId = null, dx: f64 = 0, dy: f64 = 0, fx: f64 = 0, fy: f64 = 0 };

pub const no_entry = std.math.maxInt(u32);

/// What a keyed layout call (`layoutBlockAt`, `layoutAbsolute`,
/// `layoutFlexItem`) was given and what it left of the box it laid out,
/// for the next layout to copy that subtree from (DESIGN, "Layout that
/// costs what moved"). The origin is where the call laid the box out from
/// (its containing block's left and the top it was placed at, or the
/// containing block's corner); every position below moves with the box
/// (`moveBox`), so the subtree as it stands is always the call's result
/// translated by its origin's move. The root's own fields are kept as
/// the call left them: its caller may change them after (a flex line
/// stretches an item, a split inline's offset is added to a hoisted
/// block), and a copy is the call's result, not the caller's.
pub const Entry = struct {
    ox: f64,
    oy: f64,
    /// A hash of everything else the call read from outside the subtree.
    ctx: u64,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    margin: [4]f64,
    rel_dx: f64,
    rel_dy: f64,
    stretched_h: ?f64,
    /// How far the box was moved since the call (by its callers): a box
    /// the call did not place (an inline box, a run of text: their own
    /// x and y are only what moves carried them) is that much off what
    /// the call left.
    mx: f64 = 0,
    my: f64 = 0,
    /// The fields above say a call's result (false: the record holds only
    /// a measurement, below).
    main_ok: bool = true,
    /// The last measuring call's inputs and the height it gave (a column
    /// flex item laid out for its height, then laid out again sized: the
    /// first's result is all its caller reads, `layoutFlexItem`).
    m_ok: bool = false,
    m_ctx: u64 = 0,
    m_h: f64 = 0,
};

/// How an incremental layout went (`layoutDocumentFrom`): the subtrees
/// copied from the layout before and the boxes in them, the boxes whose
/// intrinsic widths were taken from it, and the subtrees that were the
/// same as before and were laid out anyway, counted by why
/// (`Fallback`), with the widest of them.
pub const IncStats = struct {
    reused: u32 = 0,
    reused_boxes: u32 = 0,
    /// Measuring calls answered by the layout before's height.
    measures_reused: u32 = 0,
    widths_reused: u32 = 0,
    /// Boxes whose subtree was the same as before (style, content,
    /// children), counted at the top of each such subtree.
    same_boxes: u32 = 0,
    fallbacks: [std.enums.values(Fallback).len]u32 = @splat(0),
    widest: u32 = 0,
    widest_why: Fallback = .none,
    /// Why the layout before was not used at all (null: it was, or there
    /// was none).
    whole_why: ?[]const u8 = null,
    /// Microseconds of its parts, when the host gave a clock (`clock`):
    /// building the boxes, matching them with the layout before, the
    /// flow, the absolutes, settling the lists.
    us: [5]u64 = @splat(0),
    /// Of the flow and the absolutes, the microseconds spent copying.
    copy_us: u64 = 0,

    pub fn note(s: *IncStats, why: Fallback, boxes: u32) void {
        s.fallbacks[@intFromEnum(why)] += 1;
        if (why != .inputs and boxes > s.widest) {
            s.widest = boxes;
            s.widest_why = why;
        }
    }
};

/// Why a subtree the same as before was laid out instead of copied.
pub const Fallback = enum {
    none,
    /// Its inputs differ: the width it is given, the floats beside a
    /// formatting context, a definite height above it. Not a fallback:
    /// its layout may well differ.
    inputs,
    /// The layout before did not lay it out by the same kind of call (or
    /// floats intruded on it there, or it was in a multicol container).
    unkept,
    /// Floats of the enclosing formatting context reach into it.
    floats,
    /// It holds, or is in, a multi-column container.
    multicol,
    /// Laid out already in this layout and not purged first.
    again,

    pub fn describe(f: Fallback) []const u8 {
        return switch (f) {
            .none => "none",
            .inputs => "its inputs changed",
            .unkept => "not kept before",
            .floats => "floats beside it",
            .multicol => "multi-column",
            .again => "laid out twice",
        };
    }
};

/// What the comparison with the layout before found for a box.
pub const Same = packed struct(u8) {
    /// Its subtree is the same as its counterpart's: kinds, elements,
    /// styles (or only what paints differs), content keys, children.
    subtree: bool = false,
    /// And its intrinsic widths are its subtree's alone (no percentage
    /// edge of an inline box, no replaced box sized by a height above it).
    widths: bool = false,
    /// Its subtree holds a multicol container.
    multicol: bool = false,
    /// Its place in this layout was copied from the layout before (and
    /// not laid out again since).
    copied: bool = false,
    _: u4 = 0,
};

pub const Layout = struct {
    /// Preferred and content-only widths by box, measured once a layout.
    /// One entry per box, appended as boxes are seen (chunked: the
    /// doubling `resize` of a list left its old buffers in the arena).
    preferred_widths: store.Chunked(MaybeWidths, 8) = .{},
    content_widths: store.Chunked(MaybeWidths, 8) = .{},
    a: std.mem.Allocator,
    doc: *const Document,
    styles: *const style.Styles,
    fonts: Fonts,
    /// The host's pictures, if it has any.
    images: ?Images = null,
    /// A `position: fixed` box exists: the viewport's rows no longer
    /// move rigidly with a scroll (a host repaints whole).
    has_fixed: bool = false,
    /// A `position: sticky` box exists (the same consequence).
    has_sticky: bool = false,
    /// Some container is scrolled (the host set a `scroll_top`).
    has_scrolled: bool = false,
    /// Chunked lists (`store`): an append never moves a box or a
    /// fragment, and a bump arena never pays for a doubling.
    boxes: store.Chunked(Box, 8) = .{},
    fragments: store.Chunked(Fragment, 9) = .{},
    /// A stack for what one inline layout or measurement needs and
    /// drops — its items, its open-box lists — marked and released
    /// around each; the layout arena is a bump allocator, and a
    /// container measuring and placing its subtrees left 255,000 such
    /// lists behind on the Guardian's front page (2026-09-28). Full,
    /// it falls back to the arena.
    scratch_buf: []u8 = &.{},
    scratch_fba: std.heap.FixedBufferAllocator = undefined,
    /// Dead fragments in the store (see `resetLines`).
    dead_fragments: usize = 0,
    root: BoxId = 0,
    viewport_w: f64,
    viewport_h: f64,
    /// The document's height after layout (the root's border box).
    height: f64 = 0,
    /// Boxes to lay out last: absolutely positioned ones with their
    /// containing block.
    absolutes: std.ArrayList(Absolute) = .empty,
    /// Every float placed, in the coordinates of the document.
    floats: std.ArrayList(FloatRec) = .empty,
    /// Multi-column layout's records (`layoutMulticol`): the fragments
    /// of the boxes broken across columns, and every multicol
    /// container's rows of columns.
    column_pieces: std.ArrayList(ColumnPiece) = .empty,
    column_rows: std.ArrayList(ColumnRow) = .empty,
    root_style: Computed = .{},
    /// The inline formatting context being collected is resolved by the
    /// bidi algorithm (`needsBidi`): its words wait for their levels to
    /// be measured.
    bidi_collect: bool = false,
    /// The viewport's `overflow` (x, y), propagated from the root
    /// element or the body (`propagatedOverflow`).
    viewport_overflow: [2]style.Overflow = .{ .visible, .visible },
    /// The incremental layout (`layoutDocumentFrom`): the layout before,
    /// read while this one is built (null once it is done), each box's
    /// counterpart in it (`no_entry`: none), what the comparison found
    /// (`Same`) and each subtree's size, the keyed calls' records, and
    /// how it went.
    prev: ?*const Layout = null,
    match: []BoxId = &.{},
    same: []Same = &.{},
    sizes: []u32 = &.{},
    entries: store.Chunked(Entry, 8) = .{},
    inc: IncStats = .{},
    /// Nonzero while a multicol container lays its strip out: what is in
    /// it is moved line by line after, so no keyed call there is kept.
    multicol_depth: u32 = 0,
    /// The zoom the layout was made at (`style.px_scale`).
    px_scale: f64 = 1,
    /// The layout before's boxes as this one's (valid for the subtree
    /// being copied), and its floats and absolutes by box (lazily made).
    old_to_new: []BoxId = &.{},
    old_float: []u32 = &.{},
    old_abs: []u32 = &.{},
    /// While the boxes are built: the ids of the children of the boxes
    /// being built, innermost last, and where the innermost's begin
    /// (`addBox`, `openBox`, `closeBox`).
    build_stack: std.ArrayList(BoxId) = .empty,
    build_mark: usize = 0,

    pub fn box(l: *Layout, id: BoxId) *Box {
        return l.boxes.at(id);
    }
    pub fn get(l: *const Layout, id: BoxId) *const Box {
        return l.boxes.get(id);
    }
};

const FloatRec = struct { box: BoxId, x: f64, y: f64, w: f64, h: f64, left: bool, bfc: BoxId };

/// Lay out a document for a viewport. The styles must be the ones
/// computed for it; the result's boxes hold every position a painter
/// needs.
pub fn layoutDocument(a: std.mem.Allocator, doc: *const Document, styles: *const style.Styles, fonts: Fonts, viewport_w: f64, viewport_h: f64) Error!*Layout {
    return layoutDocumentWith(a, doc, styles, fonts, null, viewport_w, viewport_h);
}

/// The layout under construction, for a page that runs out of memory
/// building it to say how far it got: set until the layout succeeds, so
/// the caller's error path still finds it (a `defer` cleared it first);
/// a page clears it when it resets its layout arena, since the struct
/// lives there.
pub var in_progress: ?*const Layout = null;

/// The same, with the host's pictures for `img` sizes.
pub fn layoutDocumentWith(a: std.mem.Allocator, doc: *const Document, styles: *const style.Styles, fonts: Fonts, images: ?Images, viewport_w: f64, viewport_h: f64) Error!*Layout {
    return layoutDocumentFrom(a, doc, styles, fonts, images, viewport_w, viewport_h, null);
}

/// A clock for the layout's own account of its parts (nanoseconds, any
/// epoch): the host sets it; null, nothing is timed.
pub var clock: ?*const fn () u64 = null;

fn now() u64 {
    return if (clock) |c| c() else 0;
}

/// The same, made from `prev` — the layout of this document before its
/// latest changes, with the same fonts, still alive — where it can be
/// (DESIGN, "Layout that costs what moved"): the box tree is built
/// again, each box is matched with its counterpart in `prev`, and a
/// subtree whose styles, content and children are as they were and
/// whose inputs (the width and origin it is laid out from, the floats
/// beside it, the heights above it) are too is copied from `prev`,
/// translated, instead of laid out; its intrinsic widths likewise. The
/// result is the layout from scratch, box for box (`firstDifference`
/// says where it is not; the tests and `WEBSHOT_CHECKINC` hold it to
/// that). `prev` may be freed once this returns.
pub fn layoutDocumentFrom(a: std.mem.Allocator, doc: *const Document, styles: *const style.Styles, fonts: Fonts, images: ?Images, viewport_w: f64, viewport_h: f64, prev: ?*const Layout) Error!*Layout {
    var t = now();
    const l = try a.create(Layout);
    l.* = .{ .a = a, .doc = doc, .styles = styles, .fonts = fonts, .images = images, .viewport_w = viewport_w, .viewport_h = viewport_h, .px_scale = style.px_scale };
    // Taken raw: `alloc` in a safe build fills all 2 MB with 0xAA, every
    // layout (each a script's read forced), and what the stack hands out
    // goes through `alloc` again, which fills each block it gives.
    l.scratch_buf = (a.rawAlloc(scratch_size, .of(u8), @returnAddress()) orelse return error.OutOfMemory)[0..scratch_size];
    l.scratch_fba = std.heap.FixedBufferAllocator.init(l.scratch_buf);
    in_progress = l;
    l.root_style.display = .block;
    try l.boxes.append(a, .{ .kind = .root, .node = null, .style = &l.root_style });
    // The root element's box is the html element's, a block under the
    // initial containing block.
    // The build stack lives in the scratch, the only thing there while
    // the boxes are built.
    const scratch_mark = l.scratch_fba.end_index;
    const saved = openBox(l);
    var c = doc.get(dom.document_id).first_child;
    while (c) |cid| : (c = doc.get(cid).next) {
        if (doc.get(cid).kind == .element) try buildBoxes(l, l.root, cid);
    }
    try closeBox(l, l.root, saved);
    l.build_stack = .empty;
    l.scratch_fba.end_index = scratch_mark;
    try wrapInlines(l, l.root);
    lap(l, 0, &t);
    if (prev) |p| {
        if (p.px_scale != l.px_scale) {
            l.inc.whole_why = "the zoom changed";
        } else if (p.doc != doc) {
            l.inc.whole_why = "another document";
        } else try matchPrev(l, p);
    }
    lap(l, 1, &t);
    defer {
        l.prev = null;
        l.old_to_new = &.{};
    }
    // The initial containing block is the viewport.
    const root = l.box(l.root);
    root.x = 0;
    root.y = 0;
    root.w = viewport_w;
    root.h = viewport_h;
    var bfc: Bfc = .{ .root = l.root };
    _ = try layoutBlockChildren(l, l.root, &bfc);
    var height: f64 = 0;
    for (root.children.items) |ch| {
        const b = l.get(ch);
        height = @max(height, b.y + b.h + b.margin[2]);
    }
    for (l.floats.items) |f| height = @max(height, f.y + f.h);
    height = @max(height, try flowOverflow(l));
    root.h = @max(viewport_h, height);
    lap(l, 2, &t);
    // Absolutely positioned boxes, against their containing blocks, in
    // the tree's order (box order): the list's order is when each was
    // first met, which a measurement whose widths were kept, or a copied
    // subtree, meets differently — and the fragments they make are in
    // the order they are laid out. Laying one out can add those inside it
    // to the list: they come after it in the tree, and the rest of the
    // list is sorted again.
    const ByBox = struct {
        fn lt(_: void, x: Absolute, y: Absolute) bool {
            return x.box < y.box;
        }
    };
    sorted.stable(Absolute, l.absolutes.items, {}, ByBox.lt);
    var ai: usize = 0;
    while (ai < l.absolutes.items.len) : (ai += 1) {
        const ab = l.absolutes.items[ai];
        const before = l.absolutes.items.len;
        try layoutAbsolute(l, ab.box, ab.cb);
        if (l.absolutes.items.len != before) sorted.stable(Absolute, l.absolutes.items[ai + 1 ..], {}, ByBox.lt);
    }
    // An absolute box an overflow box clips (CSS Overflow 3 §2.2: the
    // clipped part is not scrollable overflow of anything above) makes
    // the document no taller: the clipping box is in the flow already.
    for (l.absolutes.items) |ab| {
        const b = l.get(ab.box);
        if (overflowClipper(l, ab.box)) |clip| {
            const cs = l.get(clip).style;
            if (cs.overflow_y != .visible or cs.overflow_x != .clip) continue;
        }
        root.h = @max(root.h, b.y + b.h);
    }
    l.height = root.h;
    lap(l, 3, &t);
    try settle(l);
    lap(l, 4, &t);
    in_progress = null;
    return l;
}

fn lap(l: *Layout, part: usize, t: *u64) void {
    if (clock == null) return;
    const n = now();
    l.inc.us[part] = (n -| t.*) / 1000;
    t.* = n;
}

/// A layout's lists in the order a layout from scratch and one made from
/// the layout before both give: the dead fragments packed out (a subtree
/// laid out twice — a flex item measured, then sized — leaves some; a
/// copied one none), the absolutes and floats in box order, which is the
/// tree's (an absolute's place in the list was when it was first met,
/// and a measurement whose widths were kept met it later; painting
/// absolutes of the same `z-index` in tree order is CSS 2.1 Appendix E's
/// rule besides). And whether a sticky box exists, from the boxes laid
/// out (a copied one says so as one laid out does).
fn settle(l: *Layout) Error!void {
    // The boxes whose places came from the layout before.
    for (l.same) |s| l.inc.reused_boxes += @intFromBool(s.copied);
    // (By a scan: `dead_fragments` loses count when `resetLines` cuts
    // the store back over dead ones counted with live ones between.)
    for (0..l.fragments.len) |fi| if (l.fragments.get(fi).dead) {
        compactFragments(l);
        break;
    };
    for (0..l.boxes.len) |i| {
        const b = l.get(@intCast(i));
        if (b.laid_out and b.style.position == .sticky) {
            l.has_sticky = true;
            break;
        }
    }
    const ByBox = struct {
        fn abs(_: void, x: Absolute, y: Absolute) bool {
            return x.box < y.box;
        }
        fn flt(_: void, x: FloatRec, y: FloatRec) bool {
            return x.box < y.box;
        }
    };
    sorted.stable(Absolute, l.absolutes.items, {}, ByBox.abs);
    sorted.stable(FloatRec, l.floats.items, {}, ByBox.flt);
}

// --------------------------------------------------------- box building

/// A box built under `parent`, the box whose children are being built
/// (`openBox`): its id goes on the build stack, and the parent's list is
/// made at `closeBox`, exactly as long as it is. A list grown by appends
/// took 16 ids at its first (an `ArrayList`'s first growth), 64 bytes a
/// parent, and a bump arena keeps every buffer a growth left behind:
/// 65 bytes a box on a streamed page of 121,695 boxes (2026-12-20).
fn addBox(l: *Layout, parent: BoxId, b: Box) Error!BoxId {
    var nb = b;
    nb.parent = parent;
    try l.boxes.append(l.a, nb);
    const id: BoxId = @intCast(l.boxes.len - 1);
    try l.build_stack.append(sa(l), id);
    return id;
}

/// The box whose children are built next: the stack's height marks
/// where they start. Returns the mark to give `closeBox`.
fn openBox(l: *Layout) usize {
    const saved = l.build_mark;
    l.build_mark = l.build_stack.items.len;
    return saved;
}

/// `bid`'s children are the stack above its mark: its list, exactly.
fn closeBox(l: *Layout, bid: BoxId, saved: usize) Error!void {
    try setChildren(l, bid, l.build_stack.items[l.build_mark..]);
    l.build_stack.items.len = l.build_mark;
    l.build_mark = saved;
}

/// A box's list of children, a copy of `ids` as long as it is.
fn setChildren(l: *Layout, bid: BoxId, ids: []const BoxId) Error!void {
    l.box(bid).children = if (ids.len == 0) .empty else .fromOwnedSlice(try l.a.dupe(BoxId, ids));
}

fn isBlockDisplay(d: style.Display) bool {
    return switch (d) {
        .block, .list_item, .flex, .grid, .table, .table_row, .table_row_group, .table_header_group, .table_footer_group, .table_caption, .table_cell, .flow_root => true,
        else => false,
    };
}

fn isInlineBlockDisplay(d: style.Display) bool {
    return switch (d) {
        .inline_block, .inline_flex, .inline_grid, .inline_table => true,
        else => false,
    };
}

/// Elements whose content is not laid out as their children (replaced
/// or form controls): an atomic inline with a size of its own. A
/// `button` is not one: its content is laid out, in its own face.
fn isReplaced(l: *const Layout, id: NodeId) bool {
    const doc = l.doc;
    const n = doc.get(id);
    // An `<object>` is a picture only once its data has decoded; until
    // then (and when it never does: an unknown type, a 404) its content
    // is its fallback, laid out as any element's.
    if (n.namespace == .html and std.mem.eql(u8, n.name, "object")) {
        const imgs = l.images orelse return false;
        return imgs.get(id) != null;
    }
    // An outermost `<svg>` in HTML is a picture of its own markup.
    if (n.namespace == .svg and std.mem.eql(u8, n.name, "svg")) {
        const p = n.parent orelse return true;
        return doc.get(p).namespace != .svg;
    }
    if (n.namespace != .html or n.name.len < 3 or n.name.len > 8) return false;
    return (std.mem.eql(u8, n.name, "img") or std.mem.eql(u8, n.name, "input") or std.mem.eql(u8, n.name, "select") or std.mem.eql(u8, n.name, "textarea") or std.mem.eql(u8, n.name, "video") or std.mem.eql(u8, n.name, "canvas") or std.mem.eql(u8, n.name, "iframe") or std.mem.eql(u8, n.name, "svg") or std.mem.eql(u8, n.name, "embed") or std.mem.eql(u8, n.name, "object") or std.mem.eql(u8, n.name, "meter") or std.mem.eql(u8, n.name, "progress"));
}

fn buildBoxes(l: *Layout, parent: BoxId, id: NodeId) Error!void {
    const doc = l.doc;
    const n = doc.get(id);
    switch (n.kind) {
        .text => {
            if (n.text.items.len == 0) return;
            if (blankDropped(l, parent, id, n.text.items)) return;
            _ = try addBox(l, parent, .{ .kind = .text, .node = id, .style = l.get(parent).style, .text = n.text.items, .key = std.hash.Wyhash.hash(1, n.text.items) });
            return;
        },
        .element => {},
        else => return,
    }
    const st = try propagatedOverflow(l, id, l.styles.get(id));
    if (st.display == .none) return;
    // Columns size nothing yet (their widths are not read): no boxes.
    if (st.display == .table_column or st.display == .table_column_group) return;
    // Children in the flat tree (CSS Scoping §2.2): a shadow host's are
    // its shadow tree's, a slot's what is assigned to it — the node
    // tree's own when the document has no shadow root.
    if (st.display == .contents) {
        try buildGenerated(l, parent, id, .before);
        var c = doc.flatFirst(id);
        while (c) |cid| : (c = doc.flatNext(cid)) try buildBoxes(l, parent, cid);
        try buildGenerated(l, parent, id, .after);
        return;
    }
    const replaced = isReplaced(l, id);
    var kind: Kind = .inline_box;
    if (replaced) {
        kind = if (isBlockDisplay(st.display)) .block else .inline_block;
    } else if (isBlockDisplay(st.display)) {
        kind = .block;
    } else if (isInlineBlockDisplay(st.display)) {
        kind = .inline_block;
    }
    if (doc.isHtml(id, "br")) kind = .br;
    const bid = try addBox(l, parent, .{ .kind = kind, .node = id, .style = st });
    if (replaced) l.box(bid).key = replacedKey(l, id);
    if (st.display == .table_cell) l.box(bid).key = std.hash.Wyhash.hash(3, std.mem.asBytes(&[2]u32{ spanAttr(l, id, "colspan"), spanAttr(l, id, "rowspan") }));
    if (kind == .br or replaced) return;
    if (st.display == .list_item) {
        l.box(bid).marker_text = try markerText(l, id, st);
        l.box(bid).key ^= std.hash.Wyhash.hash(4, l.box(bid).marker_text);
    }
    // `content-visibility: hidden` skips the contents, generated ones
    // too (CSS Containment 2 §4.1): the box is laid out empty.
    const saved = openBox(l);
    if (!st.content_hidden) {
        try buildGenerated(l, bid, id, .before);
        var c = doc.flatFirst(id);
        while (c) |cid| : (c = doc.flatNext(cid)) try buildBoxes(l, bid, cid);
        try buildGenerated(l, bid, id, .after);
    }
    try closeBox(l, bid, saved);
    try finishContainer(l, bid);
}

/// White space that the box tree's own fix-ups would leave out of the
/// tree, known when its text node is met: a box is not built for it.
/// Built, such a box was in the list and in no parent's children — on a
/// heavy site's front page 1,451 of 2,218 boxes (2026-12-20,
/// `WEBSHOT_LAYOUTMEM`), each a box's bytes in every layout. Only what
/// is certain now: in a flex or grid container all such text goes
/// (`wrapFlexItems`); in a block container whose last child so far is an
/// in-flow block that is not a table part (or, before its first child,
/// whose next sibling making a box is one: `blockFollows`), the container
/// has a block and this text is inline, so `wrapInlines` drops it, and
/// `fixTableParts` would have closed no run on it that the block had not
/// closed.
/// Before a container's first child: whether the next sibling that makes
/// a box (comments, white space and `display: none` passed by) is an
/// in-flow block that is not a table part — then the container has a
/// block and the white space before it goes as any other. Anything not
/// known yet (a `display: contents` element, whose children take its
/// place) says no.
fn blockFollows(l: *const Layout, node: NodeId) bool {
    const doc = l.doc;
    var s = doc.flatNext(node);
    while (s) |sid| : (s = doc.flatNext(sid)) {
        const n = doc.get(sid);
        switch (n.kind) {
            .text => if (n.text.items.len == 0 or isBlank(n.text.items)) continue else return false,
            .element => {},
            else => continue,
        }
        const st = l.styles.get(sid);
        if (st.display == .none) continue;
        if (st.display == .contents) return false;
        if (!isBlockDisplay(st.display) or isTablePart(st.display) or doc.isHtml(sid, "br")) return false;
        return st.float == .none and st.position != .absolute and st.position != .fixed;
    }
    return false;
}

fn blankDropped(l: *const Layout, parent: BoxId, node: NodeId, text: []const u8) bool {
    const pb = l.get(parent);
    if (pb.style.white_space == .pre or pb.style.white_space == .pre_wrap) return false;
    if (pb.kind != .block and pb.kind != .inline_block) return false;
    if (!isBlank(text)) return false;
    if (isFlexDisplay(pb.style.display) or isGridDisplay(pb.style.display)) return true;
    // Its children so far: the build stack above the innermost mark
    // (`parent` is the box being built; a `display: contents` element
    // builds into it).
    const kids = l.build_stack.items[l.build_mark..];
    if (kids.len == 0) return blockFollows(l, node);
    const last = l.get(kids[kids.len - 1]);
    return last.isBlockLevel() and !last.isOutOfFlow() and last.kind != .text and !isTablePart(last.style.display);
}

/// CSS Overflow 3 §3.3: the root element's `overflow` applies to the
/// viewport — or, when the root's is `visible`, the first `body`
/// child's — and the element it came from is `visible` in use: no
/// clip, no formatting context of its own. Wikipedia's portal sets
/// `body { overflow-x: hidden }`; taken as the body's own, it made the
/// body a BFC that kept `main`'s 40 px top margin inside it (2026-12-15).
/// The element's used style is a copy; the computed one (what
/// `getComputedStyle` reads) is unchanged.
fn propagatedOverflow(l: *Layout, id: NodeId, st: *const Computed) Error!*const Computed {
    if (st.overflow_x == .visible and st.overflow_y == .visible) return st;
    const doc = l.doc;
    const p = doc.get(id).parent orelse return st;
    if (doc.get(p).kind != .document) {
        // The body: a child of an html root whose own overflow is visible.
        if (!doc.isHtml(id, "body") or !doc.isHtml(p, "html")) return st;
        const pp = doc.get(p).parent orelse return st;
        if (doc.get(pp).kind != .document) return st;
        const root_st = l.styles.get(p);
        if (root_st.overflow_x != .visible or root_st.overflow_y != .visible) return st;
        var s = doc.get(p).first_child;
        while (s) |sid| : (s = doc.get(sid).next) {
            if (sid == id) break;
            if (doc.isHtml(sid, "body")) return st;
        }
    }
    l.viewport_overflow = .{ st.overflow_x, st.overflow_y };
    const used = try l.a.create(Computed);
    used.* = st.*;
    used.overflow_x = .visible;
    used.overflow_y = .visible;
    return used;
}

/// The `::before` or `::after` box of element `id` (CSS Generated
/// Content 3, CSS Pseudo-Elements 4 §2), when its style makes one: a box
/// of its own display with no node, first or last among `parent`'s
/// children, holding its generated text as a text box. Replaced
/// elements and `br` have none (as in every engine).
fn buildGenerated(l: *Layout, parent: BoxId, id: NodeId, pe: style.PseudoElement) Error!void {
    const st = l.styles.pseudoOf(id, pe) orelse return;
    const items = switch (st.content) {
        .items => |it| it,
        else => return,
    };
    var kind: Kind = .inline_box;
    if (isBlockDisplay(st.display)) {
        kind = .block;
    } else if (isInlineBlockDisplay(st.display)) {
        kind = .inline_block;
    }
    const bid = try addBox(l, parent, .{ .kind = kind, .node = null, .style = st, .generated = true });
    const text = try generatedText(l, id, items);
    const saved = openBox(l);
    if (text.len > 0) _ = try addBox(l, bid, .{ .kind = .text, .node = null, .style = st, .text = text, .generated = true, .key = std.hash.Wyhash.hash(1, text) });
    try closeBox(l, bid, saved);
    if (kind != .inline_box) try finishContainer(l, bid);
}

/// A `content` list as text: strings as written, `attr()` the
/// originating element's attribute (empty when absent), quotes the
/// English pair, `counter(list-item)` the element's ordinal; another
/// counter is not tracked and reads 0.
fn generatedText(l: *Layout, id: NodeId, items: []const style.ContentItem) Error![]const u8 {
    if (items.len == 1 and items[0] == .text) return items[0].text;
    var out: std.ArrayList(u8) = .empty;
    for (items) |it| switch (it) {
        .text => |t| try out.appendSlice(l.a, t),
        .attr => |name| try out.appendSlice(l.a, l.doc.getAttr(id, name) orelse ""),
        .open_quote => try out.appendSlice(l.a, "\u{201c}"),
        .close_quote => try out.appendSlice(l.a, "\u{201d}"),
        .counter => |c| {
            const n: usize = if (std.ascii.eqlIgnoreCase(c.name, "list-item")) listOrdinal(l, id) else 0;
            try appendCounter(l, &out, n, c.style);
        },
    };
    return out.items;
}

/// The ordinal of a list item among its parent's list-item children
/// (`start` honoured), or of the nearest list-item ancestor's.
fn listOrdinal(l: *Layout, id_in: NodeId) usize {
    const doc = l.doc;
    var id = id_in;
    while (doc.get(id).kind != .element or l.styles.get(id).display != .list_item) id = doc.get(id).parent orelse return 0;
    var n: usize = 1;
    if (doc.get(id).parent) |p| {
        if (doc.getAttr(p, "start")) |s| n = std.fmt.parseInt(usize, s, 10) catch 1;
        var s = doc.get(p).first_child;
        while (s) |sid| : (s = doc.get(sid).next) {
            if (sid == id) break;
            if (doc.get(sid).kind == .element and l.styles.get(sid).display == .list_item) n += 1;
        }
    }
    return n;
}

fn appendCounter(l: *Layout, out: *std.ArrayList(u8), n: usize, st: style.ListStyleType) Error!void {
    var buf: [16]u8 = undefined;
    switch (st) {
        .none => {},
        .disc => try out.appendSlice(l.a, "\u{2022}"),
        .circle => try out.appendSlice(l.a, "\u{25e6}"),
        .square => try out.appendSlice(l.a, "\u{25aa}"),
        .disclosure_closed => try out.appendSlice(l.a, "\u{25ba}"),
        .disclosure_open => try out.appendSlice(l.a, "\u{25bc}"),
        .lower_alpha, .upper_alpha => if (n >= 1) {
            const base: usize = if (st == .upper_alpha) 'A' else 'a';
            try out.append(l.a, @intCast(base + (n - 1) % 26));
        } else try out.append(l.a, '0'),
        .lower_roman => try out.appendSlice(l.a, roman(&buf, n, false)),
        .upper_roman => try out.appendSlice(l.a, roman(&buf, n, true)),
        .decimal => try out.print(l.a, "{d}", .{n}),
    }
}

/// What a container's children become once they are all built: a flex
/// or grid container's items, a block's table parts and anonymous
/// blocks.
fn finishContainer(l: *Layout, bid: BoxId) Error!void {
    const st = l.get(bid).style;
    const kind = l.get(bid).kind;
    if (isFlexDisplay(st.display) or isGridDisplay(st.display)) {
        // A grid's children become items exactly as a flex container's.
        try wrapFlexItems(l, bid);
    } else if (kind == .block or kind == .inline_block) {
        try fixTableParts(l, bid);
        try wrapInlines(l, bid);
    }
}

fn isFlexDisplay(d: style.Display) bool {
    return d == .flex or d == .inline_flex;
}

fn isFlexContainer(b: *const Box) bool {
    return (b.kind == .block or b.kind == .inline_block) and isFlexDisplay(b.style.display);
}

/// A flex container's children become flex items: every in-flow element
/// child is blockified (its own box, laid out as a block whatever its
/// display), each run of text becomes an anonymous block item, and
/// whitespace-only text between items is nothing. Floats do not float
/// in a flex container; absolutes stay out of flow.
fn wrapFlexItems(l: *Layout, id: BoxId) Error!void {
    try splitInlines(l, id);
    // The new lists are made in the scratch and copied out exactly
    // (`Rewrap`); the old one is read as it stands.
    var rw: Rewrap = .{ .mark = l.scratch_fba.end_index };
    defer l.scratch_fba.end_index = rw.mark;
    const old = l.get(id).children.items;
    for (old) |c| {
        const cb = l.box(c);
        if (cb.isPositioned()) {
            try rw.direct(l, c);
            continue;
        }
        if (cb.kind == .text) {
            if (isBlank(cb.text) and cb.style.white_space != .pre and cb.style.white_space != .pre_wrap) continue;
            try rw.wrapped(l, id, c, true);
            continue;
        }
        l.box(c).item = true;
        // Blockified: an inline element, an inline-block, a br, a marker
        // all lay out as a block-level item of their own. (`wrapInlines`
        // appends boxes, so the box is fetched again after it: a pointer
        // held across the append wrote into a freed list and made the
        // tree a cycle, 2026-09-18.)
        const kind = cb.kind;
        if (kind == .inline_box or kind == .inline_block or kind == .br) {
            if (kind == .inline_box) try wrapInlines(l, c);
            l.box(c).kind = .block;
        }
        try rw.direct(l, c);
    }
    try rw.finish(l, id);
}

/// A container's children made again with runs of them wrapped in
/// anonymous blocks (`wrapFlexItems`, `wrapInlines`): the new list and
/// each wrapper's are gathered in the scratch, then copied out as long as
/// they are (a list grown by appends in the layout's arena took 16 ids at
/// its first growth, and left each growth's buffer behind).
const Rewrap = struct {
    mark: usize,
    out: std.ArrayList(BoxId) = .empty,
    /// Every wrapper's children, one run after another, and where each
    /// wrapper's begins.
    members: std.ArrayList(BoxId) = .empty,
    anons: std.ArrayList(struct { box: BoxId, first: u32 }) = .empty,
    /// The wrapper being filled.
    open: ?BoxId = null,

    /// A child of the container itself; the open wrapper closes.
    fn direct(rw: *Rewrap, l: *Layout, c: BoxId) Error!void {
        try rw.out.append(sa(l), c);
        rw.open = null;
    }

    /// A child into the open wrapper, opened first when there is none
    /// (a flex item's wrapper is an item).
    fn wrapped(rw: *Rewrap, l: *Layout, id: BoxId, c: BoxId, item: bool) Error!void {
        if (rw.open == null) {
            try l.boxes.append(l.a, .{ .kind = .anon_block, .node = null, .style = try anonStyle(l, l.get(id).style), .parent = id, .item = item });
            const an: BoxId = @intCast(l.boxes.len - 1);
            rw.open = an;
            try rw.out.append(sa(l), an);
            try rw.anons.append(sa(l), .{ .box = an, .first = @intCast(rw.members.items.len) });
        }
        try rw.members.append(sa(l), c);
        l.box(c).parent = rw.open;
    }

    /// An out-of-flow child: into the open wrapper, else the container's.
    fn joinOpen(rw: *Rewrap, l: *Layout, c: BoxId) Error!void {
        if (rw.open) |an| {
            try rw.members.append(sa(l), c);
            l.box(c).parent = an;
        } else try rw.out.append(sa(l), c);
    }

    fn finish(rw: *Rewrap, l: *Layout, id: BoxId) Error!void {
        for (rw.anons.items, 0..) |an, i| {
            const end = if (i + 1 < rw.anons.items.len) rw.anons.items[i + 1].first else rw.members.items.len;
            try setChildren(l, an.box, rw.members.items[an.first..end]);
        }
        try setChildren(l, id, rw.out.items);
    }
};

fn markerText(l: *Layout, id: NodeId, st: *const Computed) Error![]const u8 {
    switch (st.list_style_type) {
        .none => return "",
        .disc => return "\u{2022} ",
        .circle => return "\u{25e6} ",
        .square => return "\u{25aa} ",
        // A summary's disclosure triangle (CSS Lists 3 §3.1), in the
        // shapes the system faces have (WGL4's).
        .disclosure_closed => return "\u{25ba} ",
        .disclosure_open => return "\u{25bc} ",
        else => {},
    }
    // The item's ordinal among its list-item siblings (a `start`
    // attribute on the list is honoured).
    var n: usize = 1;
    const doc = l.doc;
    if (doc.get(id).parent) |p| {
        if (doc.getAttr(p, "start")) |s| n = std.fmt.parseInt(usize, s, 10) catch 1;
        var s = doc.get(p).first_child;
        while (s) |sid| : (s = doc.get(sid).next) {
            if (sid == id) break;
            if (doc.get(sid).kind == .element and l.styles.get(sid).display == .list_item) n += 1;
        }
    }
    return switch (st.list_style_type) {
        .decimal => try std.fmt.allocPrint(l.a, "{d}. ", .{n}),
        .lower_alpha => try std.fmt.allocPrint(l.a, "{c}. ", .{@as(u8, @intCast('a' + (n - 1) % 26))}),
        .upper_alpha => try std.fmt.allocPrint(l.a, "{c}. ", .{@as(u8, @intCast('A' + (n - 1) % 26))}),
        .lower_roman => blk: {
            var buf: [16]u8 = undefined;
            break :blk try std.fmt.allocPrint(l.a, "{s}. ", .{roman(&buf, n, false)});
        },
        .upper_roman => blk: {
            var buf: [16]u8 = undefined;
            break :blk try std.fmt.allocPrint(l.a, "{s}. ", .{roman(&buf, n, true)});
        },
        else => "",
    };
}

// Into the caller's buffer: nothing a user program links may be
// `threadlocal` (no thread-local storage there; see encoding.zig).
fn roman(roman_buf: *[16]u8, n_in: usize, upper: bool) []const u8 {
    const vals = [_]usize{ 1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1 };
    const syms = [_][]const u8{ "m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i" };
    var n: usize = @min(n_in, 3999);
    var len: usize = 0;
    for (vals, syms) |v, s| while (n >= v) {
        for (s) |c| {
            if (len == roman_buf.len) break;
            roman_buf[len] = if (upper) std.ascii.toUpper(c) else c;
            len += 1;
        }
        n -= v;
    };
    return roman_buf[0..len];
}

/// A block container with both block-level and inline-level children
/// wraps each run of inline-level children in an anonymous block, so
/// every child is block-level or every child is inline-level.
fn wrapInlines(l: *Layout, id: BoxId) Error!void {
    try splitInlines(l, id);
    const children = l.get(id).children.items;
    var has_block = false;
    var has_inline = false;
    for (children) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue;
        if (cb.isBlockLevel()) has_block = true else has_inline = true;
    }
    if (!has_block or !has_inline) return;
    var rw: Rewrap = .{ .mark = l.scratch_fba.end_index };
    defer l.scratch_fba.end_index = rw.mark;
    for (children) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) {
            // Out of flow: joins the open anonymous block (it follows
            // inline content) or else stays a direct child between blocks.
            try rw.joinOpen(l, c);
            continue;
        }
        if (!cb.isBlockLevel()) {
            // Whitespace-only text between blocks is nothing.
            if (cb.kind == .text and isBlank(cb.text) and cb.style.white_space != .pre and cb.style.white_space != .pre_wrap) continue;
            try rw.wrapped(l, id, c, false);
        } else try rw.direct(l, c);
    }
    try rw.finish(l, id);
}

/// CSS 2.1 §9.2.1.1: a block-level box inside an inline box breaks the
/// inline around it. Every inline child of `id` that holds an in-flow
/// block (however deep) is replaced by its pieces — inline boxes for
/// the runs before and after, sharing the node and style, and the
/// blocks themselves hoisted to `id`'s level, where the anonymous
/// block wrapping then takes over.
fn splitInlines(l: *Layout, id: BoxId) Error!void {
    var needs = false;
    for (l.get(id).children.items) |c| if (containsBlock(l, c)) {
        needs = true;
    };
    if (!needs) return;
    const old = try l.a.dupe(BoxId, l.get(id).children.items);
    var out: std.ArrayList(BoxId) = .empty;
    for (old) |c| {
        if (containsBlock(l, c)) try splitInline(l, c, id, &out) else try out.append(l.a, c);
    }
    l.box(id).children = out;
}

fn containsBlock(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind != .inline_box) return false;
    for (b.children.items) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue;
        if (cb.isBlockLevel() or containsBlock(l, c)) return true;
    }
    return false;
}

fn splitInline(l: *Layout, ib: BoxId, container: BoxId, out: *std.ArrayList(BoxId)) Error!void {
    const kids = try l.a.dupe(BoxId, l.get(ib).children.items);
    // The original box is the first piece; later pieces are fresh boxes
    // with the same node and style.
    var cur = ib;
    l.box(cur).children = .empty;
    l.box(cur).parent = container;
    l.box(cur).split = true;
    var first = true;
    for (kids) |k| {
        const kb = l.get(k);
        if (kb.isBlockLevel() and !kb.isOutOfFlow()) {
            try closePiece(l, cur, first, out);
            first = false;
            try out.append(l.a, k);
            l.box(k).parent = container;
            cur = try newPiece(l, ib, container);
        } else if (containsBlock(l, k)) {
            var sub: std.ArrayList(BoxId) = .empty;
            try splitInline(l, k, container, &sub);
            for (sub.items) |piece| {
                if (l.get(piece).isBlockLevel()) {
                    try closePiece(l, cur, first, out);
                    first = false;
                    try out.append(l.a, piece);
                    cur = try newPiece(l, ib, container);
                } else {
                    try l.box(cur).children.append(l.a, piece);
                    l.box(piece).parent = cur;
                }
            }
        } else {
            try l.box(cur).children.append(l.a, k);
            l.box(k).parent = cur;
        }
    }
    try closePiece(l, cur, first, out);
}

fn newPiece(l: *Layout, like: BoxId, container: BoxId) Error!BoxId {
    const src = l.get(like);
    try l.boxes.append(l.a, .{ .kind = .inline_box, .node = src.node, .style = src.style, .parent = container, .split = true });
    return @intCast(l.boxes.len - 1);
}

/// The blocks a split inline box's element holds, hoisted beside its
/// pieces: the union of their border boxes, which an inline's geometry
/// takes with its fragments' (CSSOM View: the client rects of an inline
/// split by blocks include the blocks; Google's `span#footer`, two
/// blocks and no text of its own, had no box at all, 2026-12-15).
/// Null for a box that was not split or holds no block.
/// A rect of box `id` (x, y, w, h, in the layout's coordinates) as the
/// screen shows it: carried through the `transform` of the box and of
/// every ancestor that has one beyond a translation (a translation is in
/// the boxes' places already), innermost first, each about its
/// `transform-origin` — the bounding box of the result, as
/// `getBoundingClientRect` gives (CSSOM View §6.1). Reddit's gallery
/// backdrops are `scale(1.2)`: Chrome says 840×648 where the box is
/// 700×540.
pub fn transformedRect(l: *const Layout, id: BoxId, rect: [4]f64) [4]f64 {
    var r = rect;
    var cur: ?BoxId = id;
    while (cur) |c| : (cur = l.get(c).parent) {
        const b = l.get(c);
        if (b.kind == .text or b.style.transform_fns.len == 0) continue;
        const m = transformMatrix(b);
        var x0: f64 = std.math.inf(f64);
        var y0: f64 = std.math.inf(f64);
        var x1: f64 = -std.math.inf(f64);
        var y1: f64 = -std.math.inf(f64);
        for ([_][2]f64{ .{ r[0], r[1] }, .{ r[0] + r[2], r[1] }, .{ r[0], r[1] + r[3] }, .{ r[0] + r[2], r[1] + r[3] } }) |p| {
            const x = m[0] * p[0] + m[2] * p[1] + m[4];
            const y = m[1] * p[0] + m[3] * p[1] + m[5];
            x0 = @min(x0, x);
            y0 = @min(y0, y);
            x1 = @max(x1, x);
            y1 = @max(y1, y);
        }
        if (!std.math.isFinite(x0 + y0 + x1 + y1)) continue;
        r = .{ x0, y0, x1 - x0, y1 - y0 };
    }
    return r;
}

/// A box's transform in the layout's coordinates: its functions in
/// order about its origin, CSS's `matrix(a, b, c, d, e, f)`.
pub fn transformMatrix(b: *const Box) [6]f64 {
    const st = b.style;
    const ox = b.x + resolveLP(st.transform_origin[0], b.w);
    const oy = b.y + resolveLP(st.transform_origin[1], b.h);
    var m: [6]f64 = .{ 1, 0, 0, 1, ox, oy };
    for (st.transform_fns) |f| {
        const fm: [6]f64 = switch (f) {
            .translate => |t| .{ 1, 0, 0, 1, resolveLP(t[0], b.w), resolveLP(t[1], b.h) },
            .scale => |s| .{ s[0], 0, 0, s[1], 0, 0 },
            .rotate => |deg| blk: {
                const rad = deg * std.math.pi / 180;
                break :blk .{ @cos(rad), @sin(rad), -@sin(rad), @cos(rad), 0, 0 };
            },
            .skew => |sk| .{ 1, @tan(sk[1] * std.math.pi / 180), @tan(sk[0] * std.math.pi / 180), 1, 0, 0 },
            .matrix => |mm| mm,
        };
        m = mulAffine(m, fm);
    }
    return mulAffine(m, .{ 1, 0, 0, 1, -ox, -oy });
}

fn mulAffine(m: [6]f64, n: [6]f64) [6]f64 {
    return .{
        m[0] * n[0] + m[2] * n[1],
        m[1] * n[0] + m[3] * n[1],
        m[0] * n[2] + m[2] * n[3],
        m[1] * n[2] + m[3] * n[3],
        m[0] * n[4] + m[2] * n[5] + m[4],
        m[1] * n[4] + m[3] * n[5] + m[5],
    };
}

pub fn hoistedRect(l: *const Layout, id: BoxId) ?[4]f64 {
    const b = l.get(id);
    if (!b.split) return null;
    const node = b.node orelse return null;
    var container = b.parent orelse return null;
    if (l.get(container).kind == .anon_block) container = l.get(container).parent orelse return null;
    const stop = l.get(container).node;
    var have = false;
    var r: [4]f64 = .{ 0, 0, 0, 0 };
    for (l.get(container).children.items) |c| {
        const cb = l.get(c);
        if (cb.kind == .anon_block or !cb.isBlockLevel() or cb.isOutOfFlow()) continue;
        // Inside the element, by the document: it was hoisted from it.
        var n = cb.node;
        const inside = while (n) |nid| {
            if (nid == node) break true;
            if (stop != null and nid == stop.?) break false;
            n = l.doc.flatParent(nid);
        } else false;
        if (!inside) continue;
        const x0 = if (have) @min(r[0], cb.x) else cb.x;
        const y0 = if (have) @min(r[1], cb.y) else cb.y;
        const x1 = if (have) @max(r[0] + r[2], cb.x + cb.w) else cb.x + cb.w;
        const y1 = if (have) @max(r[1] + r[3], cb.y + cb.h) else cb.y + cb.h;
        r = .{ x0, y0, x1 - x0, y1 - y0 };
        have = true;
    }
    return if (have) r else null;
}

/// An empty piece is dropped, except the first, which carries the
/// inline's opening edge.
fn closePiece(l: *Layout, piece: BoxId, first: bool, out: *std.ArrayList(BoxId)) Error!void {
    if (first or l.get(piece).children.items.len > 0) try out.append(l.a, piece);
}

fn anonStyle(l: *Layout, parent: *const style.Computed) Error!*const style.Computed {
    const st = try l.a.create(style.Computed);
    st.* = style.anonymous(parent);
    return st;
}

fn isBlank(s: []const u8) bool {
    for (s) |c| if (c != ' ' and c != '\t' and c != '\n' and c != '\r' and c != 0x0c) return false;
    return true;
}

// ---------------------------------------------------------- resolving

fn resolveLP(lp: style.LengthPercent, base: f64) f64 {
    return switch (lp) {
        .px => |x| x,
        .percent => |p| base * p / 100,
        .calc => |m| m.of(base),
    };
}

fn resolveLA(la: style.LengthAuto, base: f64) ?f64 {
    return switch (la) {
        .px => |x| x,
        .percent => |p| base * p / 100,
        .calc => |m| m.of(base),
        .auto => null,
    };
}

/// Margins, padding and borders in pixels against the containing
/// block's width (`auto` margins as null).
fn resolveEdges(b: *Box, cb_w: f64) [4]?f64 {
    const st = b.style;
    var margins: [4]?f64 = undefined;
    for (0..4) |i| {
        margins[i] = resolveLA(st.margin[i], cb_w);
        b.padding[i] = resolveLP(st.padding[i], cb_w);
        b.border[i] = st.borderWidth(i);
    }
    return margins;
}

fn horizontalExtras(b: *const Box) f64 {
    return b.padding[1] + b.padding[3] + b.border[1] + b.border[3];
}

fn verticalExtras(b: *const Box) f64 {
    return b.padding[0] + b.padding[2] + b.border[0] + b.border[2];
}

/// The used width of a box's content from its `width` (border-box
/// sizing subtracted) and the min/max constraints.
fn constrainWidth(b: *const Box, w: f64, cb_w: f64) f64 {
    var out = w;
    const st = b.style;
    // Measuring intrinsic widths, a percentage max-width is `none` (it
    // would be of a width the measurement is finding).
    if (measuring > 0 and st.max_width != .px) return @max(out, resolveLP(st.min_width, cb_w) - (if (st.box_sizing == .border_box) horizontalExtras(b) else 0), 0);
    switch (st.max_width) {
        .none => {},
        .px => |x| out = @min(out, if (st.box_sizing == .border_box) x - horizontalExtras(b) else x),
        .percent => |p| out = @min(out, cb_w * p / 100 - (if (st.box_sizing == .border_box) horizontalExtras(b) else 0)),
        .calc => |m| out = @min(out, m.of(cb_w) - (if (st.box_sizing == .border_box) horizontalExtras(b) else 0)),
    }
    const min = resolveLP(st.min_width, cb_w) - (if (st.box_sizing == .border_box) horizontalExtras(b) else 0);
    return @max(out, min, 0);
}

// --------------------------------------------------------------- floats

const Bfc = struct {
    root: BoxId,
};

/// The space between floats at a vertical range, inside [x0, x1).
fn floatBounds(l: *const Layout, bfc: *const Bfc, y0: f64, y1: f64, x0: f64, x1: f64) struct { left: f64, right: f64 } {
    var left = x0;
    var right = x1;
    for (l.floats.items) |f| {
        if (f.bfc != bfc.root) continue;
        if (f.y >= y1 or f.y + f.h <= y0) continue;
        if (f.left) left = @max(left, f.x + f.w) else right = @min(right, f.x);
    }
    return .{ .left = left, .right = right };
}

/// The next y at which the float situation changes below `y`.
fn nextFloatEdge(l: *const Layout, bfc: *const Bfc, y: f64) ?f64 {
    var best: ?f64 = null;
    for (l.floats.items) |f| {
        if (f.bfc != bfc.root) continue;
        const bottom = f.y + f.h;
        if (bottom > y and (best == null or bottom < best.?)) best = bottom;
    }
    return best;
}

fn clearY(l: *const Layout, bfc: *const Bfc, clear: style.Clear, y: f64) f64 {
    var out = y;
    for (l.floats.items) |f| {
        if (f.bfc != bfc.root) continue;
        const wanted = switch (clear) {
            .none, .inline_start, .inline_end => false, // resolved by the cascade
            .left => f.left,
            .right => !f.left,
            .both => true,
        };
        if (wanted) out = @max(out, f.y + f.h);
    }
    return out;
}

fn placeFloat(l: *Layout, id: BoxId, bfc: *const Bfc, cb_x: f64, cb_w: f64, y_start: f64) Error!void {
    const b = l.box(id);
    // Lay it out to know its size: shrink-to-fit width.
    const margins = resolveEdges(b, cb_w);
    b.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
    var inner: Bfc = .{ .root = id };
    const avail = cb_w - b.margin[1] - b.margin[3] - horizontalExtras(b);
    const width = if (resolveLA(b.style.width, cb_w)) |w| (if (b.style.box_sizing == .border_box) w - horizontalExtras(b) else w) else if (try intrinsicWidth(l, id, avail)) |w| w else blk: {
        // Shrink-to-fit: the preferred widths are border-box ones (a
        // float with borders was as wide again as them, 2026-10-07).
        const pref = try preferredWidths(l, id);
        const extras = horizontalExtras(b);
        break :blk @min(@max(pref.min - extras, avail), pref.max - extras);
    };
    b.w = constrainWidth(b, width, cb_w) + horizontalExtras(b);
    b.x = 0;
    b.y = 0;
    try layoutBlockContents(l, id, &inner, cb_w);
    const outer_w = b.w + b.margin[1] + b.margin[3];
    const outer_h = b.h + b.margin[0] + b.margin[2];
    // The topmost place at or below y_start where it fits beside the
    // floats already there; a float never sits above an earlier one.
    var y = y_start;
    for (l.floats.items) |f| if (f.bfc == bfc.root) {
        y = @max(y, f.y);
    };
    // Its own `clear`: below the earlier floats it names (CSS 2.1
    // §9.5.2; Wikipedia's footer stacks its two sidebars this way).
    if (b.style.clear != .none) y = clearY(l, bfc, b.style.clear, y);
    while (true) {
        const bounds = floatBounds(l, bfc, y, y + @max(outer_h, 1), cb_x, cb_x + cb_w);
        if (bounds.right - bounds.left >= outer_w or nextFloatEdge(l, bfc, y) == null) {
            const x = if (b.style.float == .left) bounds.left else bounds.right - outer_w;
            try moveBox(l, id, x + b.margin[3] - b.x, y + b.margin[0] - b.y);
            try l.floats.append(l.a, .{ .box = id, .x = x, .y = y, .w = outer_w, .h = outer_h, .left = b.style.float == .left, .bfc = bfc.root });
            return;
        }
        y = nextFloatEdge(l, bfc, y).?;
    }
}

/// Move a box and everything in it.
fn moveBox(l: *Layout, id: BoxId, dx: f64, dy: f64) Error!void {
    if (dx == 0 and dy == 0) return;
    const b = l.box(id);
    // A box the layout never placed (an inline box, a run of text: their
    // places are their fragments) has no position to move: what moves
    // would leave there is only the sum of the moves above it, which a
    // copied subtree (`copySubtree`) could not say.
    if (b.laid_out) {
        b.x += dx;
        b.y += dy;
    }
    for (b.lines.items) |*ln| {
        ln.x += dx;
        ln.y += dy;
        ln.baseline += dy;
        for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
            const f = l.fragments.at(fi);
            f.x += dx;
            f.y += dy;
            f.baseline += dy;
        }
    }
    if (b.entry != no_entry) {
        const e = l.entries.at(b.entry);
        e.ox += dx;
        e.oy += dy;
        e.x += dx;
        e.y += dy;
        e.mx += dx;
        e.my += dy;
    }
    for (l.floats.items) |*f| if (f.box == id) {
        f.x += dx;
        f.y += dy;
    };
    // The box store is chunked: a box never moves, so its children list
    // is walked in place (a copy per move was 41,000 allocations on the
    // Guardian's front page, whose lines move their boxes at every pass).
    for (b.children.items) |c| try moveBox(l, c, dx, dy);
}

// ------------------------------------------------------- block layout

const Margin = struct {
    pos: f64 = 0,
    neg: f64 = 0,

    fn add(m: *Margin, v: f64) void {
        if (v >= 0) m.pos = @max(m.pos, v) else m.neg = @min(m.neg, v);
    }
    fn value(m: Margin) f64 {
        return m.pos + m.neg;
    }
};

fn isBfcRoot(b: *const Box) bool {
    if (b.kind == .root or b.kind == .inline_block) return true;
    // The root element's box: its margins never collapse with its
    // children's (CSS 2.1 §8.3.1), so body's margin stays inside html.
    if (b.parent == 0 and b.node != null and b.kind == .block) return true;
    // A flex or grid item (CSS Flexbox §4, Grid §6): a child's margin
    // stays inside it. Vector's site notice (`margin: 24px 0`) in a grid
    // item at 1920 px lost its 24 px through the item (2026-12-15).
    if (b.item) return true;
    // A multicol container (CSS Multicol 1 §2: it establishes one).
    if (b.kind == .block and hasColumns(b)) return true;
    if (b.isOutOfFlow()) return true;
    if (b.style.overflow_x != .visible or b.style.overflow_y != .visible) return true;
    // A flex container is an independent formatting context (Flexbox §3):
    // never empty to collapse through, its floats its items' own (one of
    // whitespace and floats was laid out as an empty block, its floats
    // in the context outside it, 2026-12-15).
    return b.style.display == .flow_root or b.style.display == .table or b.style.display == .table_cell or b.style.display == .grid or b.style.display == .inline_grid or b.style.display == .flex or b.style.display == .inline_flex;
}

fn topCollapsible(b: *const Box) bool {
    return b.border[0] == 0 and b.padding[0] == 0 and !isBfcRoot(b) and b.kind != .inline_block;
}

fn bottomCollapsible(b: *const Box) bool {
    return b.border[2] == 0 and b.padding[2] == 0 and !isBfcRoot(b) and b.style.height == .auto and b.style.min_height.px == 0 and b.kind != .inline_block;
}

fn bottomCollapsibleIn(l: *const Layout, b: *const Box) bool {
    return b.border[2] == 0 and b.padding[2] == 0 and !isBfcRoot(b) and heightIsAuto(l, b) and b.style.min_height.px == 0 and b.kind != .inline_block;
}

/// Does this block hold nothing that separates its top and bottom
/// margins (no lines, no in-flow child with content, no height)?
/// Whether a box's `height` is auto for layout: `auto`, or a percentage
/// (or calc) against a containing block whose height is itself auto
/// (CSS 2.1 §10.5 — Acid2's `.empty { height: 10% }` is empty).
fn heightIsAuto(l: *const Layout, b: *const Box) bool {
    switch (b.style.height) {
        .auto => return true,
        .px => return false,
        .percent, .calc => {
            const p = b.parent orelse return true;
            return definiteContentH(l, p) == null;
        },
    }
}

fn collapsesThrough(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind == .inline_block or b.kind == .root) return false;
    // A picture or a control has a height of its own (a picture that has
    // not arrived and has no size yet is 0 tall, and still not empty).
    if (isReplacedBox(l, b)) return false;
    // From the style: a box asked before it is laid out (a parent's
    // `collapsedTop` looking through its first child) has no used
    // borders or padding yet. An empty bordered `hr` in a padded block
    // read as empty, and its margin pushed the whole page down
    // (2026-12-17).
    for ([2]usize{ 0, 2 }) |i| {
        if (b.style.borderWidth(i) != 0) return false;
        switch (b.style.padding[i]) {
            .px, .percent => |v| if (v != 0) return false,
            .calc => |m| if (m.px != 0 or m.pct != 0) return false,
        }
    }
    if (!heightIsAuto(l, b) or resolveLP(b.style.min_height, 0) > 0) return false;
    if (isBfcRoot(b)) return false;
    if (hasInlineContent(l, id)) return !hasVisibleInline(l, id);
    for (b.children.items) |c| {
        if (l.get(c).isOutOfFlow()) continue;
        if (!collapsesThrough(l, c)) return false;
    }
    return true;
}

fn hasInlineContent(l: *const Layout, id: BoxId) bool {
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue;
        if (!cb.isBlockLevel()) return true;
    }
    return false;
}

fn hasVisibleInline(l: *const Layout, id: BoxId) bool {
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue;
        switch (cb.kind) {
            .text => if (!isBlank(cb.text) or cb.style.white_space == .pre or cb.style.white_space == .pre_wrap) return true,
            .inline_box => if (hasVisibleInline(l, c) or cb.border[0] != 0 or cb.padding[0] != 0) return true,
            .br, .inline_block, .marker => return true,
            else => {},
        }
    }
    return false;
}

/// The margin a block's top collapses into: its own with its first
/// in-flow child's, when nothing separates them.
fn collapsedTop(l: *Layout, id: BoxId, cb_w: f64) Error!Margin {
    const b = l.box(id);
    var m: Margin = .{};
    const margins = resolveEdges(b, cb_w);
    m.add(margins[0] orelse 0);
    if (!topCollapsible(b) or hasInlineContent(l, id)) return m;
    for (b.children.items) |c| {
        if (l.get(c).isOutOfFlow()) continue;
        if (l.get(c).style.clear != .none) break; // clearance separates
        const inner_w = @max(0, cb_w - (margins[1] orelse 0) - (margins[3] orelse 0) - horizontalExtras(b));
        if (collapsesThrough(l, c)) {
            // Its top and bottom margins adjoin each other and this
            // top, and so do the next child's.
            const through = throughMargins(l, c, inner_w);
            m.add(through.pos);
            m.add(through.neg);
            continue;
        }
        const cm = try collapsedTop(l, c, inner_w);
        m.add(cm.pos);
        m.add(cm.neg);
        break;
    }
    return m;
}

/// Every margin of a box that collapses through, and of the in-flow
/// boxes in it (all of them collapse through too): one set of adjoining
/// margins (CSS 2.1 §8.3.1).
fn throughMargins(l: *Layout, id: BoxId, cb_w: f64) Margin {
    const b = l.box(id);
    var m: Margin = .{};
    const e = resolveEdges(b, cb_w);
    m.add(e[0] orelse 0);
    m.add(e[2] orelse 0);
    for (b.children.items) |c| {
        if (l.get(c).isOutOfFlow()) continue;
        const sub = throughMargins(l, c, cb_w);
        m.add(sub.pos);
        m.add(sub.neg);
    }
    return m;
}

/// The result of laying out a block's children: where the flow ended
/// and the margin still pending below it.
const FlowEnd = struct { cursor: f64, pending: Margin };

/// Lay out `id`'s block-level children below its content top; `id`'s
/// border box is already positioned and sized in width.
fn layoutBlockChildren(l: *Layout, id: BoxId, bfc: *Bfc) Error!FlowEnd {
    const b = l.box(id);
    const cb_x = b.contentX();
    const cb_w = b.contentW();
    var cursor = b.contentY();
    var pending: Margin = .{};
    // A collapsible top means the parent's caller already placed the
    // first child's top margin above this box.
    var first_collapsed = topCollapsible(b) and b.kind != .root;
    const children = try l.a.dupe(BoxId, b.children.items);
    for (children) |c| {
        const cb = l.box(c);
        if (cb.isPositioned()) {
            // Where the next block would start: after what is collapsed so far.
            try addAbsoluteAt(l, c, .{ .anchor = id, .dy = cursor + pending.value() - b.contentY() });
            continue;
        }
        if (cb.isFloat()) {
            try placeFloat(l, c, bfc, cb_x, cb_w, cursor + pending.value());
            continue;
        }
        const top = try collapsedTop(l, c, cb_w);
        // Clearance (CSS 2.1 §9.5.2): where the border edge would land
        // with every margin collapsed — the hypothetical position — is
        // held against the floats to clear; when it is not past them,
        // the edge lands at their bottom, the box's own top margin spent
        // inside the clearance (which may be negative: Acid2's smile).
        if (cb.style.clear != .none) {
            // A first child's top margin already sits above the parent.
            var hyp = pending;
            if (!first_collapsed) {
                hyp.add(top.pos);
                hyp.add(top.neg);
            }
            const hyp_border = cursor + hyp.value();
            const cleared = clearY(l, bfc, cb.style.clear, hyp_border);
            if (cleared > hyp_border) {
                cursor = if (first_collapsed) cleared else cleared - top.value();
                pending = .{};
            }
        }
        if (first_collapsed) {
            // Already above us: the child starts at the content top. So
            // does the next one when this one collapses through: its
            // margin joined the same collapsed top (an empty span before
            // the Main Page's first paragraph had the paragraph's margin
            // counted twice, 8 px low beside its float, 2026-12-15).
            if (!collapsesThrough(l, c)) first_collapsed = false;
        } else {
            pending.add(top.pos);
            pending.add(top.neg);
        }
        if (collapsesThrough(l, c)) {
            // Its bottom margin — and its empty descendants' (Acid2's
            // `.empty` holds a child with a -6em bottom) — join the same
            // pending margin; it takes no room.
            try positionEmptyBlock(l, c, bfc, cb_x, cursor + pending.value(), cb_w);
            // Still among the first: its bottom margin is in the
            // collapsed top above this box too (`collapsedTop`). A
            // site notice's 24 px came back below it, under Vector's
            // empty notice (2026-12-15).
            if (first_collapsed) continue;
            const bottom = try collapsedBottom(l, c);
            pending.add(bottom.pos);
            pending.add(bottom.neg);
            continue;
        }
        const y = cursor + pending.value();
        pending = .{};
        try layoutBlockAt(l, c, bfc, cb_x, y, cb_w);
        // A block split out of a relatively positioned inline moves with it.
        const split_off = splitAncestorOffset(l, c, cb_w);
        if (split_off[0] != 0 or split_off[1] != 0) {
            try moveBox(l, c, split_off[0], split_off[1]);
            l.box(c).rel_dx += split_off[0];
            l.box(c).rel_dy += split_off[1];
        }
        const laid = l.get(c);
        cursor = laid.y - laid.rel_dy + laid.h;
        // The child's bottom margin (collapsed with its last child's)
        // waits for the next sibling or the parent's bottom.
        const bottom = try collapsedBottom(l, c);
        pending.add(bottom.pos);
        pending.add(bottom.neg);
    }
    return .{ .cursor = cursor, .pending = pending };
}

fn positionEmptyBlock(l: *Layout, id: BoxId, bfc: *Bfc, cb_x: f64, y: f64, cb_w: f64) Error!void {
    const b = l.box(id);
    const margins = resolveEdges(b, cb_w);
    b.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
    b.x = cb_x + b.margin[3];
    b.y = y;
    // Its own width when it has one: the floats it places go by it.
    b.w = if (resolveLA(b.style.width, cb_w)) |w| (if (b.style.box_sizing == .border_box) w else w + horizontalExtras(b)) else @max(0, cb_w - b.margin[1] - b.margin[3]);
    // From the right in a right-to-left containing block.
    if (cbRtl(l, b)) b.x = cb_x + cb_w - b.margin[1] - b.w;
    b.h = 0;
    b.laid_out = true;
    const children = try l.a.dupe(BoxId, b.children.items);
    for (children) |c| {
        const cb = l.get(c);
        // An empty block still places what floats out of it.
        if (cb.isPositioned()) {
            try addAbsoluteAt(l, c, .{ .anchor = id });
        } else if (cb.isFloat()) {
            try placeFloat(l, c, bfc, b.x, b.w, y);
        } else try positionEmptyBlock(l, c, bfc, b.x, y, b.w);
    }
}

fn collapsedBottom(l: *Layout, id: BoxId) Error!Margin {
    const b = l.get(id);
    var m: Margin = .{};
    m.add(b.margin[2]);
    if (!bottomCollapsibleIn(l, b) or hasInlineContent(l, id)) return m;
    var i = b.children.items.len;
    while (i > 0) {
        i -= 1;
        const c = b.children.items[i];
        if (l.get(c).isOutOfFlow()) continue;
        const cm = try collapsedBottom(l, c);
        m.add(cm.pos);
        m.add(cm.neg);
        if (collapsesThrough(l, c)) continue;
        break;
    }
    return m;
}

/// What a relative box's percentage `top`/`bottom` resolve against: its
/// containing block's content height when that is specified, else
/// nothing (CSS 2.1 §9.3.2: as `auto`).
/// A relative box's vertical inset: a percentage, or a calc with one,
/// against an indefinite containing-block height is `auto`.
fn relativeInset(lp: style.LengthAuto, cb_h: f64, definite: bool) ?f64 {
    switch (lp) {
        .auto => return null,
        .px => |x| return x,
        .percent => |pc| return if (definite) cb_h * pc / 100 else null,
        .calc => |m| return if (definite or m.pct == 0) m.of(cb_h) else null,
    }
}

fn relativeCbDefinite(l: *const Layout, id: BoxId) bool {
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.kind == .anon_block or pb.kind == .inline_box) continue;
        if (pb.kind == .root) return false;
        return pb.style.height != .auto;
    }
    return false;
}

fn relativeCbHeight(l: *const Layout, id: BoxId) f64 {
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.kind == .anon_block or pb.kind == .inline_box) continue;
        if (pb.kind == .root) return 0;
        return if (pb.style.height == .auto) 0 else pb.contentH();
    }
    return 0;
}

fn containingBlockFor(l: *const Layout, id: BoxId) BoxId {
    // A transformed ancestor is a containing block for absolute and
    // fixed descendants (CSS Transforms §2); a fixed box's is otherwise
    // the viewport: the root, whose height is the viewport's for an
    // absolute (`layoutAbsolute`).
    const fixed = l.get(id).style.position == .fixed;
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.kind == .root) return pid;
        if (pb.kind == .anon_block) continue;
        // So is a box with a filter or a backdrop filter (Filter Effects
        // 1 §4, 2 §3) or `contain: paint` (CSS Containment 2 §3.3).
        if (pb.style.has_transform or pb.style.has_filter or pb.style.has_backdrop_filter or pb.style.contain_paint) return pid;
        if (!fixed and pb.style.position != .static) return pid;
    }
    return l.root;
}

/// Whether `b`'s containing block centres its block children as well
/// as its lines: `text-align: -webkit-center`, what `<center>` and
/// `align=center` mean (HTML's rendering section: "align descendants").
fn centresBlocks(l: *Layout, b: *const Box) bool {
    const p = b.parent orelse return false;
    return l.box(p).style.text_align == ._webkit_center;
}

/// Whether `b`'s containing block (its parent box) reads right to left.
fn cbRtl(l: *const Layout, b: *const Box) bool {
    const p = b.parent orelse return false;
    return l.get(p).style.direction == .rtl;
}

/// Lay out a block-level box with its border box's top at `y`, inside
/// a containing block of content width `cb_w` at `cb_x` — or copy it
/// from the layout before, when it and its inputs are as they were.
fn layoutBlockAt(l: *Layout, id: BoxId, bfc: *Bfc, cb_x: f64, y: f64, cb_w: f64) Error!void {
    const ctx = blockCtx(l, id, bfc, cb_x, y, cb_w);
    if (try reuse(l, id, ctx, cb_x, y, bfc.root)) return;
    try layoutBlockFresh(l, id, bfc, cb_x, y, cb_w);
    if (ctx) |c| try recordEntry(l, id, c, cb_x, y);
}

fn layoutBlockFresh(l: *Layout, id: BoxId, bfc: *Bfc, cb_x: f64, y: f64, cb_w: f64) Error!void {
    const b = l.box(id);
    const margins = resolveEdges(b, cb_w);
    const st = b.style;
    // Width: auto fills; a fixed width with auto margins centres.
    const extras = horizontalExtras(b);
    var ml = margins[3];
    var mr = margins[1];
    var content_w: f64 = undefined;
    const replaced_w: ?f64 = if (isReplacedBox(l, b)) blk: {
        for (0..4) |i| b.padding[i] = resolveLP(st.padding[i], cb_w);
        break :blk replacedSize(l, id, cb_w)[0];
    } else if (isTableBox(b)) blk: {
        // A table: its width, or shrink-to-fit — never narrower than its
        // columns' minimum.
        const tw = try tableWidths(l, id);
        const min_c = tw.min - extras;
        if (resolveLA(st.width, cb_w)) |w| break :blk @max(min_c, if (st.box_sizing == .border_box) w - extras else w);
        const avail = cb_w - (margins[3] orelse 0) - (margins[1] orelse 0) - extras;
        break :blk @max(min_c, @min(tw.max - extras, avail));
    } else null;
    var fixed_w: ?f64 = replaced_w orelse (if (resolveLA(st.width, cb_w)) |w| constrainWidth(b, if (st.box_sizing == .border_box) w - extras else w, cb_w) else null);
    if (fixed_w == null) if (try intrinsicWidth(l, id, cb_w - (ml orelse 0) - (mr orelse 0) - extras)) |w| {
        fixed_w = constrainWidth(b, w, cb_w);
    };
    if (fixed_w == null) {
        // `width: auto` that min-width or max-width changes is solved
        // again as that width (CSS 2.1 §10.4), so auto margins share
        // what is left: Wikipedia's `max-width: 99.75rem; margin: 0
        // auto` page sat at the left of a wide window under its
        // centred header (2026-12-15).
        const tentative = cb_w - (ml orelse 0) - (mr orelse 0) - extras;
        const c = constrainWidth(b, tentative, cb_w);
        if (@abs(c - tentative) > 0.001 and !(tentative < 0 and c == 0)) fixed_w = c;
    }
    if (fixed_w) |cw| {
        content_w = cw;
        const rest = cb_w - content_w - extras;
        if (ml == null and mr == null) {
            ml = @max(0, rest / 2);
            mr = @max(0, rest / 2);
        } else if (ml == null) {
            ml = rest - mr.?;
        } else if (mr == null) {
            mr = rest - ml.?;
        } else if (centresBlocks(l, b) and rest - ml.? - mr.? > 0) {
            // Inside `<center>` or `align=center`: a block narrower
            // than its container is centred, margins or not.
            ml = ml.? + (rest - ml.? - mr.?) / 2;
            mr = rest - ml.?;
        } else if (cbRtl(l, b)) {
            // Over-constrained: the end margin gives (CSS 2.1 §10.3.3) —
            // the left one in a right-to-left containing block.
            ml = rest - mr.?;
        } else {
            mr = rest - ml.?;
        }
    } else {
        ml = ml orelse 0;
        mr = mr orelse 0;
        content_w = constrainWidth(b, cb_w - ml.? - mr.? - extras, cb_w);
    }
    b.margin = .{ margins[0] orelse 0, mr.?, margins[2] orelse 0, ml.? };
    b.x = cb_x + ml.?;
    b.y = y;
    b.w = content_w + extras;
    if (isBfcRoot(b) and !b.isFloat()) {
        // A BFC root beside floats narrows to fit next to them.
        const bounds = floatBounds(l, bfc, y, y + 1, cb_x, cb_x + cb_w);
        if (bounds.left > b.x) {
            const shift = bounds.left - b.x;
            b.x += shift;
            b.w = @max(0, @min(b.w, bounds.right - b.x));
        } else if (b.x + b.w > bounds.right) {
            b.w = @max(0, bounds.right - b.x);
        }
        var inner: Bfc = .{ .root = id };
        try layoutBlockContents(l, id, &inner, cb_w);
    } else {
        try layoutBlockContents(l, id, bfc, cb_w);
    }
}

/// The height of a block from its children, or its `height`.
fn layoutBlockContents(l: *Layout, id: BoxId, bfc: *Bfc, cb_w: f64) Error!void {
    const b = l.box(id);
    const st = b.style;
    var content_h: f64 = 0;
    if (id < l.same.len) l.same[id].copied = false;
    if (isReplacedBox(l, b)) {
        // Its height from its width and ratio, whatever laid it out.
        const size = replacedSizeAtWidth(l, id, cb_w, b.contentW());
        b.h = size + verticalExtras(b);
        b.laid_out = true;
        if (st.position == .relative) {
            const cb_h = relativeCbHeight(l, id);
            const definite = relativeCbDefinite(l, id);
            const dx: f64 = resolveLA(st.inset[3], cb_w) orelse -(resolveLA(st.inset[1], cb_w) orelse 0);
            const dy: f64 = relativeInset(st.inset[0], cb_h, definite) orelse -(relativeInset(st.inset[2], cb_h, definite) orelse 0);
            try moveBox(l, id, dx, dy);
            l.box(id).rel_dx += dx;
            l.box(id).rel_dy += dy;
        }
        if (st.position == .sticky) l.has_sticky = true;
        try translateBox(l, id);
        return;
    } else if (isTableBox(b)) {
        content_h = try layoutTableContents(l, id, cb_w);
    } else if (isGridContainer(b)) {
        content_h = try layoutGridContents(l, id, cb_w);
    } else if (isFlexContainer(b)) {
        content_h = try layoutFlexContents(l, id, cb_w);
    } else if (isMulticol(l, b)) {
        content_h = floatsContained(l, id, bfc, try layoutMulticol(l, id, bfc));
    } else if (hasInlineContent(l, id)) {
        content_h = try layoutInlineContent(l, id, bfc);
        // Lines with no text, no preserved white space and no inline box
        // with margins, padding or borders are zero-height (CSS 2.1
        // §9.4.2). A block that is not a formatting context of its own
        // collapses through instead (`collapsesThrough`); a flex item or
        // any other is laid out here, and kept a strut's height: Reddit's
        // empty post-flair line, 21 px under every post title.
        if (!hasVisibleInline(l, id)) content_h = 0;
        content_h = floatsContained(l, id, bfc, content_h);
    } else {
        const end = try layoutBlockChildren(l, id, bfc);
        content_h = end.cursor - b.contentY();
        // A bottom that does not collapse keeps the last child's margin
        // inside; a BFC root also reaches past its floats.
        if (!bottomCollapsible(b)) content_h += end.pending.value();
        content_h = floatsContained(l, id, bfc, content_h);
        // A list item whose content starts with a block: its outside
        // marker sits on the first line inside it, as a line of its own.
        if (b.marker_text.len > 0 and st.list_style_position == .outside and b.lines.items.len == 0) {
            if (firstLine(l, id)) |ln| {
                const font = fontOf(st);
                const m = l.fonts.metrics(font);
                const mw = l.fonts.advance(font, b.marker_text);
                const first: u32 = @intCast(l.fragments.len);
                try l.fragments.append(l.a, .{ .box = id, .kind = .marker, .x = b.contentX() - mw, .y = ln.baseline - m.ascent, .w = mw, .h = m.ascent + m.descent, .baseline = ln.baseline, .text = b.marker_text });
                try l.box(id).lines.append(l.a, .{ .x = b.contentX(), .y = ln.y, .w = 0, .h = ln.h, .baseline = ln.baseline, .first_frag = first, .frag_count = 1 });
            }
        }
    }
    const cb_h: ?f64 = if (b.parent) |p| definiteContentH(l, p) else null;
    if (st.height == .px or ((st.height == .percent or st.height == .calc) and cb_h != null)) {
        content_h = resolveLA(st.height, cb_h orelse 0).?;
        if (st.box_sizing == .border_box) content_h -= verticalExtras(b);
    }
    // `max-height` first, then `min-height`: a minimum above the maximum
    // wins (CSS 2.1 §10.7; Acid2's scalp).
    switch (st.max_height) {
        .none => {},
        .px => |x| content_h = @min(content_h, x - (if (st.box_sizing == .border_box) verticalExtras(b) else 0)),
        .percent => |p| if (cb_h) |h| {
            content_h = @min(content_h, h * p / 100 - (if (st.box_sizing == .border_box) verticalExtras(b) else 0));
        },
        .calc => |m| if (cb_h) |h| {
            content_h = @min(content_h, m.of(h) - (if (st.box_sizing == .border_box) verticalExtras(b) else 0));
        },
    }
    content_h = @max(content_h, resolveLP(st.min_height, cb_h orelse 0) - (if (st.box_sizing == .border_box) verticalExtras(b) else 0));
    b.h = @max(0, content_h) + verticalExtras(b);
    b.laid_out = true;
    // Relative positioning shifts the box after layout — the flow it
    // sits in does not move (Acid2's smile: a child moved down by
    // `bottom: -1em` once made its parent 12px taller, 2026-10-07).
    if (st.position == .relative) {
        const rel_h = relativeCbHeight(l, id);
        const definite = relativeCbDefinite(l, id);
        const dx: f64 = resolveLA(st.inset[3], cb_w) orelse -(resolveLA(st.inset[1], cb_w) orelse 0);
        const dy: f64 = relativeInset(st.inset[0], rel_h, definite) orelse -(relativeInset(st.inset[2], rel_h, definite) orelse 0);
        try moveBox(l, id, dx, dy);
        l.box(id).rel_dx += dx;
        l.box(id).rel_dy += dy;
    }
    // A sticky box stays where the flow put it; its stuck offset is the
    // painter's and the hit test's, from the scroll of the moment.
    if (st.position == .sticky) l.has_sticky = true;
    try translateBox(l, id);
}

/// `width: min-content | max-content | fit-content`: the content width
/// from the box's preferred widths (`avail` its room, for fit-content);
/// null for any other width. Vector's dropdowns are `width:
/// max-content`, absolutely positioned in a narrow button: read as
/// `auto`, shrink-to-fit gave the button's room, 64 px short
/// (2026-12-15).
fn intrinsicWidth(l: *Layout, id: BoxId, avail: f64) Error!?f64 {
    const b = l.get(id);
    if (b.style.width_fit == .none) return null;
    const pref = try preferredWidths(l, id);
    const extras = horizontalExtras(b);
    return switch (b.style.width_fit) {
        .none => unreachable,
        .min_content => pref.min - extras,
        .max_content => pref.max - extras,
        .fit_content => @min(@max(pref.min - extras, avail), pref.max - extras),
    };
}

/// How far the in-flow content reaches down the document: the
/// viewport's scrollable overflow, which is more than the root
/// element's box once that box has a height of its own. Wikipedia sets
/// `html, body { height: 100% }`; with that resolved (900 px), the
/// document measured its html box and the Main Page could not be
/// scrolled to its last 134 px (2026-12-15). What an ancestor clips
/// does not count; fixed boxes do not either, and absolutes are the
/// caller's.
fn flowOverflow(l: *Layout) Error!f64 {
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    var stack: std.ArrayList(BoxId) = .empty;
    try stack.append(sa(l), l.root);
    var bottom: f64 = 0;
    while (stack.pop()) |id| {
        const b = l.get(id);
        if (id != l.root) {
            if (b.kind == .text or b.isPositioned()) continue;
            if (b.laid_out) bottom = @max(bottom, b.y + b.h + b.margin[2]);
            if (clipsOverflow(b)) continue;
        }
        try stack.appendSlice(sa(l), b.children.items);
    }
    return bottom;
}

/// CSS 2.1 §10.6.7: an `auto` height of a block formatting context root
/// reaches the bottom margin edge of every float in it. The box is one
/// exactly when its contents are laid out in a context of their own
/// (`bfc.root == id`: an inline-block, a float, an absolute, overflow
/// not visible, flow-root, a table cell, a flex or grid item, a
/// multicol container) — whether its children are blocks or, with
/// whitespace between the floats, inline content (Wikipedia's
/// floated-project nav measured 0 px for 360, 2026-12-15).
fn floatsContained(l: *const Layout, id: BoxId, bfc: *const Bfc, content_h: f64) f64 {
    if (bfc.root != id) return content_h;
    const top = l.get(id).contentY();
    var h = content_h;
    for (l.floats.items) |f| if (f.bfc == id) {
        h = @max(h, f.y + f.h - top);
    };
    return h;
}

/// The content height a percentage `height` inside a box resolves
/// against: definite when the box's own `height` is a length, or a
/// percentage of a definite one, up to the initial containing block
/// (the viewport); null (the percentage behaves as `auto`) otherwise.
/// Read from the styles, not the laid-out box: a block has its height
/// only after its children, so `html, body { height: 100% }` gave the
/// body 0 (2026-12-15). An anonymous block passes its parent's through.
/// A flex item stretched in a row is definite at its stretched height.
/// An inline box is no containing block: a block inside one (split out
/// of it) resolves against the nearest block container (CSS 2.1 §10.1).
fn definiteContentH(l: *const Layout, id: BoxId) ?f64 {
    const b = l.get(id);
    if (b.kind == .root) return l.viewport_h;
    if (b.kind == .anon_block or b.kind == .inline_box) return definiteContentH(l, b.parent orelse return null);
    if (b.stretched_h) |h| return h;
    const st = b.style;
    const v: f64 = switch (st.height) {
        .px => |x| x,
        .percent, .calc => blk: {
            const ph = definiteContentH(l, b.parent orelse return null) orelse return null;
            break :blk resolveLA(st.height, ph).?;
        },
        .auto => return null,
    };
    return @max(0, if (st.box_sizing == .border_box) v - verticalExtras(b) else v);
}

fn layoutAbsolute(l: *Layout, id: BoxId, cb: BoxId) Error!void {
    const cbb = l.get(cb);
    const cb_x = if (cbb.kind == .root) cbb.x else cbb.x + cbb.border[3];
    const cb_y = if (cbb.kind == .root) cbb.y else cbb.y + cbb.border[0];
    const cb_w = if (cbb.kind == .root) cbb.w else cbb.w - cbb.border[1] - cbb.border[3];
    const cb_h = if (cbb.kind == .root) l.viewport_h else cbb.h - cbb.border[0] - cbb.border[2];
    // Its inputs: the containing block's size, where its static position
    // stands in it, the definite height above it (for a percentage one).
    const ctx = blk: {
        var h = std.hash.Wyhash.init(11);
        hashF(&h, cb_w);
        hashF(&h, cb_h);
        hashOptF(&h, if (l.get(id).parent) |p| definiteContentH(l, p) else null);
        h.update(&.{@intFromBool(measuring > 0)});
        for (l.absolutes.items) |ab| if (ab.box == id) {
            const sp = ab.static;
            h.update(std.mem.asBytes(&[4]f64{ sp.dx, sp.dy, sp.fx, sp.fy }));
            if (sp.anchor) |an| {
                const anb = l.get(an);
                h.update(std.mem.asBytes(&[4]f64{ anb.contentX() - cb_x, anb.contentY() - cb_y, anb.contentW(), anb.contentH() }));
            } else h.update("-");
            break;
        };
        break :blk h.final();
    };
    if (try reuse(l, id, ctx, cb_x, cb_y, id)) return;
    try layoutAbsoluteFresh(l, id, cb_x, cb_y, cb_w, cb_h);
    try recordEntry(l, id, ctx, cb_x, cb_y);
}

fn layoutAbsoluteFresh(l: *Layout, id: BoxId, cb_x: f64, cb_y: f64, cb_w: f64, cb_h: f64) Error!void {
    const b = l.box(id);
    const margins = resolveEdges(b, cb_w);
    b.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
    const st = b.style;
    const left = resolveLA(st.inset[3], cb_w);
    const right = resolveLA(st.inset[1], cb_w);
    const top = resolveLA(st.inset[0], cb_h);
    const bottom = resolveLA(st.inset[2], cb_h);
    const sp: StaticPos = for (l.absolutes.items) |ab| {
        if (ab.box == id) break ab.static;
    } else .{};
    var inner: Bfc = .{ .root = id };
    const extras = horizontalExtras(b);
    var content_w: f64 = undefined;
    // Whether the width is given (a length, a keyword such as
    // `fit-content`, a replaced box's size) rather than `auto`: then
    // `left`, `width` and `right` all set leave the auto margins the
    // room between (CSS 2.1 §10.3.7).
    var width_given = true;
    if (isReplacedBox(l, b)) {
        content_w = replacedSize(l, id, cb_w)[0];
    } else if (resolveLA(st.width, cb_w)) |w| {
        content_w = if (st.box_sizing == .border_box) w - extras else w;
    } else if (try intrinsicWidth(l, id, cb_w - (left orelse 0) - (right orelse 0) - b.margin[1] - b.margin[3] - extras)) |w| {
        content_w = w;
    } else if (left != null and right != null) {
        width_given = false;
        content_w = cb_w - left.? - right.? - b.margin[1] - b.margin[3] - extras;
    } else {
        // Shrink-to-fit: the preferred widths are border-box ones.
        width_given = false;
        const pref = try preferredWidths(l, id);
        const avail = cb_w - (left orelse 0) - (right orelse 0) - b.margin[1] - b.margin[3] - extras;
        content_w = @min(@max(pref.min - extras, avail), pref.max - extras);
    }
    b.w = constrainWidth(b, content_w, cb_w) + extras;
    // Auto margins between given insets and a given width share the
    // room (both auto: equally — unless that is negative, when the end
    // side takes it all — one auto: what is left). Reddit's carousel
    // dots, `inset-inline: 0; margin: 0 auto; width: fit-content`, sat
    // at the left (2026-12-18).
    if (width_given and left != null and right != null and (margins[1] == null or margins[3] == null)) {
        const room = cb_w - left.? - right.? - b.w;
        if (margins[1] == null and margins[3] == null) {
            if (room < 0 and !cbRtl(l, b)) {
                b.margin[3] = 0;
                b.margin[1] = room;
            } else if (room < 0) {
                b.margin[1] = 0;
                b.margin[3] = room;
            } else {
                b.margin[3] = room / 2;
                b.margin[1] = room / 2;
            }
        } else if (margins[3] == null) {
            b.margin[3] = room - b.margin[1];
        } else {
            b.margin[1] = room - b.margin[3];
        }
    }
    b.x = if (left) |x| cb_x + x + b.margin[3] else if (right) |r| cb_x + cb_w - r - b.margin[1] - b.w else cb_x + b.margin[3];
    b.y = if (top) |t| cb_y + t + b.margin[0] else if (bottom != null) cb_y else cb_y + b.margin[0];
    // Both insets auto on an axis: the static position (when the flow
    // recorded one).
    if (sp.anchor) |an| if (left == null and right == null) {
        const ab = l.get(an);
        const outer = b.w + b.margin[1] + b.margin[3];
        b.x = ab.contentX() + sp.dx + sp.fx * (ab.contentW() - outer) + b.margin[3];
    };
    if (sp.anchor != null and top == null and bottom == null and sp.fy == 0) b.y = l.get(sp.anchor.?).contentY() + sp.dy + b.margin[0];
    // The height, when the containing block gives it (CSS 2.1 §10.6.4):
    // `top` and `bottom` both set and `height` auto leave it what is
    // between them; a percentage `height` is of the containing block's
    // height, not of the box's parent's. Either is definite for the
    // box's own contents (`stretched_h`). An overlay link with `inset: 0`
    // was 0 tall (Reddit's whole-card links, 2026-12-17).
    var given_h: ?f64 = null;
    if (!isReplacedBox(l, b)) switch (st.height) {
        .auto => if (top != null and bottom != null) {
            given_h = cb_h - top.? - bottom.? - b.margin[0] - b.margin[2] - verticalExtras(b);
        },
        .px => {},
        .percent, .calc => given_h = resolveLA(st.height, cb_h).? - (if (st.box_sizing == .border_box) verticalExtras(b) else 0),
    };
    if (given_h) |gh| {
        var h = gh;
        switch (st.max_height) {
            .none => {},
            .px => |x| h = @min(h, x - (if (st.box_sizing == .border_box) verticalExtras(b) else 0)),
            .percent => |pc| h = @min(h, cb_h * pc / 100 - (if (st.box_sizing == .border_box) verticalExtras(b) else 0)),
            .calc => |m| h = @min(h, m.of(cb_h) - (if (st.box_sizing == .border_box) verticalExtras(b) else 0)),
        }
        h = @max(h, resolveLP(st.min_height, cb_h) - (if (st.box_sizing == .border_box) verticalExtras(b) else 0));
        given_h = @max(0, h);
        b.stretched_h = given_h;
    }
    try layoutBlockContents(l, id, &inner, cb_w);
    if (given_h) |h| l.box(id).h = h + verticalExtras(l.get(id));
    // Its translation (`rel_dy`, applied with its contents) stays: a bar
    // at `bottom: 0` moved down by `translateY(100%)` is off the screen,
    // not drawn at its foot (a site's hidden bottom bar, 2026-12-19).
    if (top == null and bottom != null) try moveBox(l, id, 0, cb_y + cb_h - bottom.? - b.margin[2] - l.get(id).h + l.get(id).rel_dy - l.get(id).y);
    // The same down (CSS 2.1 §10.6.4): `top`, `height` and `bottom`
    // given, an auto margin takes the room.
    if (top != null and bottom != null and (st.height != .auto or isReplacedBox(l, b)) and (margins[0] == null or margins[2] == null)) {
        const nb = l.box(id);
        const room = cb_h - top.? - bottom.? - nb.h;
        var mt = nb.margin[0];
        if (margins[0] == null and margins[2] == null) {
            mt = room / 2;
            nb.margin[2] = room / 2;
        } else if (margins[0] == null) {
            mt = room - nb.margin[2];
        } else {
            nb.margin[2] = room - mt;
        }
        const dy = mt - nb.margin[0];
        nb.margin[0] = mt;
        if (dy != 0) try moveBox(l, id, 0, dy);
    }
    if (sp.anchor) |an| if (top == null and bottom == null and sp.fy != 0) {
        // A share of the room left: known once the box has its height.
        const ab = l.get(an);
        const nb = l.get(id);
        const outer = nb.h + nb.margin[0] + nb.margin[2];
        try moveBox(l, id, 0, ab.contentY() + sp.dy + sp.fy * (ab.contentH() - outer) + nb.margin[0] + nb.rel_dy - nb.y);
    };
}

// ------------------------------------------------- multi-column layout
//
// CSS Multicol 1 by layout-then-translate: a multicol container's
// content is laid out once, at the column width, in one tall strip;
// the strip is cut into units a column break may fall between (a line,
// or a box no break may enter) and the units are dealt into columns by
// arithmetic on their positions — balancing tries column heights, not
// layouts. Each unit is then moved into its column with `moveBox` (a
// box) or `moveLine` (a line and its fragments), so every box, line and
// fragment ends where it is painted and every reader of positions —
// paint, hit testing, the cull inks, script geometry, find, focus —
// agrees without knowing about columns. A box the walk entered and a
// break cut (a `ul` whose items fill three columns) gets one fragment
// per column in `Layout.column_pieces`, its own geometry the union of
// them; the painter draws its background and borders per fragment.

/// One fragment of a box broken across columns: its border box, as an
/// offset from the box's own (the union of the fragments, so a later
/// `moveBox` of anything above carries them), and which of its edges
/// it has (`box-decoration-break: slice`).
pub const ColumnPiece = struct { box: BoxId, dx: f64, dy: f64, w: f64, h: f64, first: bool, last: bool };

/// One row of a multicol container's columns (one, or one before and
/// after each spanner): the first column's top left as an offset from
/// the container's border box, the columns' height, width and gap, and
/// how many hold content (a rule is drawn between two that both do).
pub const ColumnRow = struct { box: BoxId, dx: f64, dy: f64, h: f64, col_w: f64, gap: f64, count: u32 };

fn hasColumns(b: *const Box) bool {
    return b.style.column_count != null or b.style.column_width != null;
}

/// A block container with `column-count` or `column-width`: a multicol
/// container. A table, flex or grid container, or a picture, is not.
pub fn isMulticol(l: *const Layout, b: *const Box) bool {
    if (!hasColumns(b)) return false;
    if (b.kind != .block and b.kind != .inline_block) return false;
    return !isReplacedBox(l, b) and !isTableBox(b) and !isFlexContainer(b) and !isGridContainer(b);
}

/// The fragments of a box broken across columns (empty for any other).
pub fn columnPieces(l: *const Layout, id: BoxId) []const ColumnPiece {
    if (!l.get(id).col_split) return &.{};
    return recordsOf(ColumnPiece, l.column_pieces.items, id);
}

/// A multicol container's rows of columns.
pub fn columnRows(l: *const Layout, id: BoxId) []const ColumnRow {
    if (!l.get(id).multicol) return &.{};
    return recordsOf(ColumnRow, l.column_rows.items, id);
}

/// A box's records: appended together, so one run of the list.
fn recordsOf(comptime T: type, items: []const T, id: BoxId) []const T {
    var i: usize = 0;
    while (i < items.len and items[i].box != id) i += 1;
    var j = i;
    while (j < items.len and items[j].box == id) j += 1;
    return items[i..j];
}

/// Whether a document point is in one of a broken box's fragments.
fn inColumnPieces(l: *const Layout, id: BoxId, x: f64, y: f64) bool {
    const b = l.get(id);
    for (columnPieces(l, id)) |pc| {
        const px = b.x + pc.dx;
        const py = b.y + pc.dy;
        if (x >= px and x < px + pc.w and y >= py and y < py + pc.h) return true;
    }
    return false;
}

/// The gap between columns: `normal` is 1em (§4.1); a percentage is of
/// the content box's width.
fn columnGap(st: *const Computed, content_w: f64) f64 {
    if (st.column_gap_normal) return st.font_size;
    return @max(0, resolveLP(st.column_gap, content_w));
}

/// The used column count and width (§3.4's pseudo-algorithm, for a
/// definite available width): `column-width` is the least a column
/// may be, `column-count` the most columns there may be.
fn usedColumns(st: *const Computed, avail_in: f64, gap: f64) struct { n: u32, w: f64 } {
    const avail = @max(0, avail_in);
    if (st.column_width) |cw_in| {
        const cw = @max(cw_in, 1);
        var n: f64 = @max(1, @floor((avail + gap) / (cw + gap)));
        if (st.column_count) |c| n = @min(n, @as(f64, @floatFromInt(c)));
        return .{ .n = @intFromFloat(n), .w = @max(0, (avail + gap) / n - gap) };
    }
    const n = st.column_count orelse 1;
    const nf: f64 = @floatFromInt(n);
    return .{ .n = n, .w = @max(0, (avail - gap * (nf - 1)) / nf) };
}

/// A multicol container's intrinsic widths from its content's (the
/// outline browsers share; the spec leaves it open): with a
/// `column-width`, the content's minimum but no more than a column, and
/// the columns at that width; with only a count, the content's sizes
/// that many times over.
fn multicolWidths(st: *const Computed, content: Widths) Widths {
    const gap: f64 = if (st.column_gap_normal) st.font_size else switch (st.column_gap) {
        .px => |x| x,
        else => 0,
    };
    if (st.column_width) |cw| {
        const n: f64 = if (st.column_count) |c| @floatFromInt(c) else 1;
        const min = @min(content.min, cw);
        return .{ .min = min, .max = @max(min, cw * n + gap * (n - 1)) };
    }
    const n: f64 = @floatFromInt(st.column_count orelse 1);
    return .{ .min = content.min * n + gap * (n - 1), .max = content.max * n + gap * (n - 1) };
}

/// A unit of the strip no column break falls inside: a line of `owner`
/// (`line` its index), or the box `owner` whole. `top` is where a column
/// that begins with it begins — the top of the outermost box it is the
/// first content of, so a break before an item carries the item's top
/// edge along — and `bottom` where it ends.
const ColUnit = struct {
    top: f64,
    bottom: f64,
    owner: BoxId,
    line: u32 = no_line,
    /// A forced break before it (`break-before: column` or the previous
    /// box's `break-after: column`).
    forced: bool = false,
    /// A break before it is to be avoided (`break-before`/`-after:
    /// avoid`, or orphans and widows: two lines of a block each side).
    avoid: bool = false,
    /// The outermost `break-inside: avoid` box it is in (1-based index
    /// into `ColFlat.groups`, 0 for none).
    group: u32 = 0,
};

const no_line = std.math.maxInt(u32);

/// A box the walk entered: its units, and its border box in the strip.
const ColSpan = struct { box: BoxId, first: usize, last: usize, x: f64, y: f64, w: f64, h: f64 };

/// The strip cut into units, and what the walk carries between them.
const ColFlat = struct {
    units: std.ArrayList(ColUnit) = .empty,
    spans: std.ArrayList(ColSpan) = .empty,
    /// The heights of the `break-inside: avoid` boxes entered.
    groups: std.ArrayList(f64) = .empty,
    lead: ?f64 = null,
    forced: bool = false,
    avoid: bool = false,
    group: u32 = 0,
};

/// The orphans and widows a block keeps together (the initial `2`; the
/// properties are not read).
const col_orphans: u32 = 2;

fn colEmit(l: *Layout, f: *ColFlat, unit: ColUnit) Error!void {
    var u = unit;
    if (f.lead) |ld| u.top = @min(u.top, ld);
    u.forced = f.forced;
    u.avoid = u.avoid or f.avoid;
    u.group = f.group;
    f.lead = null;
    f.forced = false;
    f.avoid = false;
    try f.units.append(sa(l), u);
}

fn colFlattenLines(l: *Layout, f: *ColFlat, id: BoxId) Error!void {
    const n: u32 = @intCast(l.get(id).lines.items.len);
    for (0..n) |k| {
        const ln = l.get(id).lines.items[k];
        const kk: u32 = @intCast(k);
        try colEmit(l, f, .{ .top = ln.y, .bottom = ln.y + ln.h, .owner = id, .line = kk, .avoid = kk > 0 and (kk < col_orphans or n - kk < col_orphans) });
    }
}

/// Whether the walk may enter a box and break between what is in it: a
/// plain block in the container's flow. A formatting context of its own
/// (a float, an overflow box, a nested multicol, a table, flex or grid
/// container), a picture, a layer or a sticky box is a unit whole.
fn colBreakable(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind != .block and b.kind != .anon_block) return false;
    if (b.isOutOfFlow() or isBfcRoot(b) or hasColumns(b)) return false;
    if (isReplacedBox(l, b) or isTableBox(b) or isFlexContainer(b) or isGridContainer(b)) return false;
    const st = b.style;
    return !isLayerBox(b) and !st.has_transform and st.position != .sticky;
}

fn colFlattenBlocks(l: *Layout, f: *ColFlat, children: []const BoxId) Error!void {
    for (children) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue; // floats: by where they are (`colFloats`)
        const st = cb.style;
        if (st.break_before == .column) f.forced = true;
        if (st.break_before == .avoid or st.break_before == .avoid_column) f.avoid = true;
        const start = f.units.items.len;
        if (colBreakable(l, c)) {
            const lead_was = f.lead;
            if (f.lead == null) f.lead = cb.y;
            const group_was = f.group;
            if (f.group == 0 and (st.break_inside == .avoid or st.break_inside == .avoid_column)) {
                try f.groups.append(sa(l), cb.h);
                f.group = @intCast(f.groups.items.len);
            }
            if (hasInlineContent(l, c)) try colFlattenLines(l, f, c) else try colFlattenBlocks(l, f, l.get(c).children.items);
            f.group = group_was;
            if (f.units.items.len > start) {
                try f.spans.append(sa(l), .{ .box = c, .first = start, .last = f.units.items.len - 1, .x = cb.x, .y = cb.y, .w = cb.w, .h = cb.h });
            } else {
                // Nothing in it to break between: a unit itself.
                f.lead = lead_was;
                try colEmit(l, f, .{ .top = cb.y, .bottom = cb.y + cb.h, .owner = c });
            }
        } else {
            try colEmit(l, f, .{ .top = cb.y, .bottom = cb.y + cb.h, .owner = c });
        }
        if (st.break_after == .column) f.forced = true;
        if (st.break_after == .avoid or st.break_after == .avoid_column) f.avoid = true;
    }
}

const col_eps: f64 = 0.01;

/// Whether the break before unit `j` is one to avoid at column height
/// `c` (a `break-inside: avoid` box counts only while it fits a column).
fn colAvoided(f: *const ColFlat, j: usize, c: f64) bool {
    const u = f.units.items[j];
    if (u.avoid) return true;
    if (u.group != 0 and f.units.items[j - 1].group == u.group and f.groups.items[u.group - 1] <= c + col_eps) return true;
    return false;
}

const ColFit = struct { cols: u32, stretch: f64 };

/// Deal the units into columns `c` tall, filling each in turn: a unit
/// that would end past its column's bottom starts the next column (at
/// the latest break before it that is not to be avoided, else right
/// before it) unless it is the column's first, which overflows. With
/// `cols`, each unit's column; with `tops`, where each column begins in
/// the strip. Returns the columns used and the least extra height that
/// would have moved any break (what balancing adds next).
fn colAssign(l: *Layout, f: *const ColFlat, run_top: f64, c: f64, cols: ?[]u32, tops: ?*std.ArrayList(f64)) Error!ColFit {
    const units = f.units.items;
    var col: u32 = 0;
    var top = run_top;
    var start: usize = 0;
    var stretch = std.math.inf(f64);
    if (tops) |t| try t.append(sa(l), top);
    var i: usize = 0;
    while (i < units.len) {
        const u = units[i];
        var brk: ?usize = null;
        if (i > start and u.forced) {
            brk = i;
        } else if (u.bottom - top > c + col_eps) {
            stretch = @min(stretch, u.bottom - top - c);
            if (i > start) {
                var j = i;
                while (j > start and !units[j].forced and colAvoided(f, j, c)) j -= 1;
                brk = if (j == start) i else j;
            }
        }
        if (brk) |j| {
            col += 1;
            top = units[j].top;
            start = j;
            i = j;
            if (tops) |t| try t.append(sa(l), top);
            continue;
        }
        if (cols) |cs| cs[i] = col;
        i += 1;
    }
    return .{ .cols = col + 1, .stretch = stretch };
}

/// The column height for a row: the cap itself when the columns fill in
/// turn (`column-fill: auto` under a definite height), else the least
/// height at which the content fits the columns — from the content over
/// the count (and no less than its tallest unit), raised each round by
/// the least stretch that moves a break, so a few rounds of arithmetic
/// settle it — and never past the cap.
fn colHeight(l: *Layout, f: *const ColFlat, run_top: f64, n: u32, cap: ?f64, fill_auto: bool) Error!f64 {
    const units = f.units.items;
    if (units.len == 0) return 0;
    if (fill_auto) if (cap) |h| return @max(0, h);
    var bottom = run_top;
    var tallest: f64 = 0;
    var forced: u32 = 1;
    for (units, 0..) |u, i| {
        bottom = @max(bottom, u.bottom);
        tallest = @max(tallest, u.bottom - u.top);
        if (i > 0 and u.forced) forced += 1;
    }
    const total = bottom - run_top;
    const target = @max(n, forced);
    var c = @max(total / @as(f64, @floatFromInt(n)), tallest);
    var rounds: u32 = 0;
    var fits = false;
    while (rounds < 64) : (rounds += 1) {
        if (cap) |h| if (c >= h) return @max(0, h);
        const r = try colAssign(l, f, run_top, c, null, null);
        if (r.cols <= target) {
            fits = true;
            break;
        }
        if (r.stretch == std.math.inf(f64)) break;
        c += r.stretch;
    }
    if (!fits) {
        // Not settled in 64 rounds: halve between it and the whole.
        var lo = c;
        var hi = @max(total, tallest);
        for (0..30) |_| {
            const mid = (lo + hi) / 2;
            if ((try colAssign(l, f, run_top, mid, null, null)).cols <= target) hi = mid else lo = mid;
        }
        c = hi;
    }
    if (cap) |h| c = @min(c, h);
    return @max(0, c);
}

/// Move a line of `owner` and its fragments (an atomic inline's box
/// with its fragment) by `dx`, `dy`.
fn moveLine(l: *Layout, owner: BoxId, idx: u32, dx: f64, dy: f64) Error!void {
    if (dx == 0 and dy == 0) return;
    const ln = &l.box(owner).lines.items[idx];
    ln.x += dx;
    ln.y += dy;
    ln.baseline += dy;
    for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
        const fr = l.fragments.at(fi);
        fr.x += dx;
        fr.y += dy;
        fr.baseline += dy;
        if (fr.kind == .atomic) try moveBox(l, fr.box, dx, dy);
    }
}

/// Forget the column records of a subtree about to be laid out again.
fn forgetColumns(l: *Layout, id: BoxId) void {
    if (l.column_pieces.items.len == 0 and l.column_rows.items.len == 0) return;
    var i: usize = 0;
    while (i < l.column_pieces.items.len) {
        if (isDescendant(l, l.column_pieces.items[i].box, id)) {
            l.box(l.column_pieces.items[i].box).col_split = false;
            _ = l.column_pieces.orderedRemove(i);
        } else i += 1;
    }
    i = 0;
    while (i < l.column_rows.items.len) {
        if (isDescendant(l, l.column_rows.items[i].box, id)) {
            _ = l.column_rows.orderedRemove(i);
        } else i += 1;
    }
}

/// A float of the container's own formatting context, where the strip
/// put it.
const ColFloat = struct { box: BoxId, x: f64, y: f64 };

/// What a row of columns is dealt with.
const ColRowCtx = struct {
    id: BoxId,
    /// The content box's left edge and the row's top, final.
    x0: f64,
    base_y: f64,
    /// Where the row's content starts and ends in the strip.
    run_top: f64,
    run_end: f64,
    n: u32,
    col_w: f64,
    gap: f64,
    cap: ?f64,
    fill_auto: bool,
    floats: []const ColFloat,
    /// Right to left: the first column at the right (Multi-column 1 §3:
    /// columns are ordered in the inline direction).
    rtl: bool = false,

    /// How far column `k` is from the strip the content was laid in.
    fn dx(r: ColRowCtx, k: usize) f64 {
        const i = if (r.rtl) @as(usize, r.n) -| 1 -| k else k;
        return @as(f64, @floatFromInt(i)) * (r.col_w + r.gap);
    }
};

/// Deal one row's units into its columns and move everything there:
/// the units, the boxes the walk entered (broken ones get fragments),
/// and the container's floats by the column their top fell in. Returns
/// the row's height.
fn colRow(l: *Layout, f: *ColFlat, r: ColRowCtx) Error!f64 {
    const c = try colHeight(l, f, r.run_top, r.n, r.cap, r.fill_auto);
    const units = f.units.items;
    const cols = try sa(l).alloc(u32, units.len);
    var tops: std.ArrayList(f64) = .empty;
    const fit = try colAssign(l, f, r.run_top, c, cols, &tops);
    for (units, 0..) |u, i| {
        const k = cols[i];
        const dx = r.dx(k);
        const dy = r.base_y - tops.items[k];
        if (u.line == no_line) try moveBox(l, u.owner, dx, dy) else try moveLine(l, u.owner, u.line, dx, dy);
    }
    // The boxes entered: moved with their first unit's column, or, cut
    // by a break, made one fragment per column they reach.
    for (f.spans.items) |sp| {
        const k0 = cols[sp.first];
        const k1 = cols[sp.last];
        const dx0 = r.dx(k0);
        const dy0 = r.base_y - tops.items[k0];
        // A list item's outside marker beside block content is a line
        // of its own, not a unit.
        if (!hasInlineContent(l, sp.box)) for (0..l.get(sp.box).lines.items.len) |li| try moveLine(l, sp.box, @intCast(li), dx0, dy0);
        const b = l.box(sp.box);
        if (k0 == k1) {
            b.x += dx0;
            b.y += dy0;
            continue;
        }
        const first = l.column_pieces.items.len;
        var ux0 = std.math.inf(f64);
        var uy0 = std.math.inf(f64);
        var ux1 = -std.math.inf(f64);
        var uy1 = -std.math.inf(f64);
        var k = k0;
        while (k <= k1) : (k += 1) {
            const s0 = if (k == k0) sp.y else tops.items[k];
            const s1 = if (k == k1) sp.y + sp.h else tops.items[k + 1];
            const px = sp.x + r.dx(k);
            const py = s0 + r.base_y - tops.items[k];
            const ph = @max(0, s1 - s0);
            try l.column_pieces.append(l.a, .{ .box = sp.box, .dx = px, .dy = py, .w = sp.w, .h = ph, .first = k == k0, .last = k == k1 });
            ux0 = @min(ux0, px);
            uy0 = @min(uy0, py);
            ux1 = @max(ux1, px + sp.w);
            uy1 = @max(uy1, py + ph);
        }
        for (l.column_pieces.items[first..]) |*pc| {
            pc.dx -= ux0;
            pc.dy -= uy0;
        }
        b.x = ux0;
        b.y = uy0;
        b.w = ux1 - ux0;
        b.h = uy1 - uy0;
        b.col_split = true;
    }
    // The container's floats in this row, by the column their top is
    // in — those a moved unit did not carry already.
    for (r.floats) |fl| {
        if (fl.y < r.run_top or fl.y >= r.run_end) continue;
        const rec = for (l.floats.items) |rec| {
            if (rec.box == fl.box) break rec;
        } else continue;
        if (rec.x != fl.x or rec.y != fl.y) continue;
        var k: usize = 0;
        while (k + 1 < tops.items.len and tops.items[k + 1] <= fl.y) k += 1;
        try moveBox(l, fl.box, r.dx(k), r.base_y - tops.items[k]);
    }
    if (units.len > 0) {
        const cb = l.get(r.id);
        try l.column_rows.append(l.a, .{ .box = r.id, .dx = r.x0 - cb.x, .dy = r.base_y - cb.y, .h = c, .col_w = r.col_w, .gap = r.gap, .count = fit.cols });
    }
    return c;
}

/// A multicol container's content: laid out in the strip at the column
/// width, then dealt into rows of columns — one row, or one before and
/// after each spanner (`column-span: all`, a child of the container,
/// laid out again across the whole width). Returns the content height.
fn layoutMulticol(l: *Layout, id: BoxId, bfc: *Bfc) Error!f64 {
    forgetColumns(l, id);
    const b = l.box(id);
    const st = b.style;
    const full_w = b.contentW();
    const gap = columnGap(st, full_w);
    const used = usedColumns(st, full_w, gap);
    const x0 = b.contentX();
    const y0 = b.contentY();
    const inline_content = hasInlineContent(l, id);
    // The strip: the content at the column width.
    const saved_w = b.w;
    b.w = used.w + horizontalExtras(b);
    // What the strip lays out is moved a line at a time after: nothing
    // in it is kept for the next layout to copy (`recordEntry`).
    l.multicol_depth += 1;
    if (inline_content) {
        _ = try layoutInlineContent(l, id, bfc);
    } else {
        _ = try layoutBlockChildren(l, id, bfc);
    }
    l.multicol_depth -= 1;
    b.w = saved_w;
    b.multicol = true;
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    var floats: std.ArrayList(ColFloat) = .empty;
    for (l.floats.items) |fl| if (fl.bfc == id) {
        try floats.append(sa(l), .{ .box = fl.box, .x = fl.x, .y = fl.y });
    };
    // How tall the columns may be: a definite height (or max-height) caps
    // them, and under `column-fill: auto` they fill to it in turn.
    const parent_h: ?f64 = if (b.parent) |p| definiteContentH(l, p) else null;
    const bs_extra: f64 = if (st.box_sizing == .border_box) verticalExtras(b) else 0;
    var cap: ?f64 = null;
    if (st.height == .px or ((st.height == .percent or st.height == .calc) and parent_h != null)) cap = resolveLA(st.height, parent_h orelse 0).? - bs_extra;
    switch (st.max_height) {
        .none => {},
        .px => |x| cap = @min(cap orelse x - bs_extra, x - bs_extra),
        .percent, .calc => if (parent_h) |h| {
            const m = (switch (st.max_height) {
                .percent => |pc| h * pc / 100,
                .calc => |cm| cm.of(h),
                else => unreachable,
            }) - bs_extra;
            cap = @min(cap orelse m, m);
        },
    }
    const fill_auto = st.column_fill == .auto;
    var row: ColRowCtx = .{ .id = id, .x0 = x0, .base_y = y0, .run_top = y0, .run_end = std.math.inf(f64), .n = used.n, .col_w = used.w, .gap = gap, .cap = cap, .fill_auto = fill_auto, .floats = floats.items, .rtl = st.direction == .rtl };
    if (inline_content) {
        var f: ColFlat = .{};
        try colFlattenLines(l, &f, id);
        const h = try colRow(l, &f, row);
        return h;
    }
    const children = try sa(l).dupe(BoxId, l.get(id).children.items);
    var cursor = y0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= children.len) : (i += 1) {
        const spanner: ?BoxId = if (i < children.len) blk: {
            const cb = l.get(children[i]);
            break :blk if (cb.style.column_span == .all and cb.isBlockLevel() and !cb.isOutOfFlow()) children[i] else null;
        } else null;
        if (i < children.len and spanner == null) continue;
        // A row: the children since the last spanner.
        var f: ColFlat = .{};
        try colFlattenBlocks(l, &f, children[start..i]);
        row.base_y = cursor;
        row.run_end = if (spanner) |s| l.get(s).y - l.get(s).margin[0] else std.math.inf(f64);
        // Only the last row fills to the height; the rows before a
        // spanner balance.
        row.cap = if (spanner == null) (if (cap) |h| h - (cursor - y0) else null) else null;
        row.fill_auto = spanner == null and fill_auto;
        cursor += try colRow(l, &f, row);
        const s = spanner orelse break;
        // The spanner, across the whole width below the row.
        const sb = l.box(s);
        const strip_after = sb.y - sb.rel_dy + sb.h + sb.margin[2];
        try purgeSubtree(l, s);
        const mt = resolveEdges(l.box(s), full_w)[0] orelse 0;
        try layoutBlockAt(l, s, bfc, x0, cursor + mt, full_w);
        const laid = l.get(s);
        cursor = laid.y - laid.rel_dy + laid.h + laid.margin[2];
        row.run_top = strip_after;
        start = i + 1;
    }
    return cursor - y0;
}

// -------------------------------------------------------------- grid

fn isGridDisplay(d: style.Display) bool {
    return d == .grid or d == .inline_grid;
}

fn isGridContainer(b: *const Box) bool {
    return (b.kind == .block or b.kind == .inline_block) and isGridDisplay(b.style.display);
}

const GridItem = struct { box: BoxId, row0: u32, row1: u32, col0: u32, col1: u32 };

/// One axis of the explicit grid with its `auto-fill`/`auto-fit`
/// repeat expanded for `avail`: the tracks, and a map from an explicit
/// line number (1-based, before the expansion) to the line it became.
const Axis = struct {
    tracks: []style.Track,
    names: []const style.LineName,
    repeat_at: u32 = 0,
    repeat_added: u32 = 0,

    fn line(ax: *const Axis, explicit: u32) u32 {
        return if (explicit > ax.repeat_at + 1) explicit + ax.repeat_added else explicit;
    }
    fn explicitLines(ax: *const Axis) u32 {
        return @intCast(ax.tracks.len + 1);
    }
};

fn fixedTrackSize(t: style.TrackSize, avail: ?f64) ?f64 {
    return switch (t) {
        .px => |x| x,
        .percent => |p| if (avail) |a| a * p / 100 else null,
        else => null,
    };
}

fn expandAxis(l: *Layout, list: style.TrackList, avail: ?f64, gap: f64) Error!Axis {
    var tracks: std.ArrayList(style.Track) = .empty;
    const ar = list.auto_repeat orelse {
        try tracks.appendSlice(l.a, list.tracks);
        return .{ .tracks = tracks.items, .names = list.names };
    };
    // How many repetitions fit: each repeated track at its fixed size
    // (its max, else its min), the explicit ones too.
    var count: u32 = 1;
    if (avail) |av| {
        var fixed: f64 = 0;
        for (list.tracks) |t| fixed += (fixedTrackSize(t.max, av) orelse fixedTrackSize(t.min, av) orelse 0) + gap;
        var per: f64 = 0;
        for (ar.tracks) |t| per += (fixedTrackSize(t.max, av) orelse fixedTrackSize(t.min, av) orelse 0) + gap;
        if (per > 0) count = @max(1, @as(u32, @intFromFloat(@floor((av - fixed + gap) / per))));
        count = @min(count, 1000);
    }
    try tracks.appendSlice(l.a, list.tracks[0..@min(ar.at, list.tracks.len)]);
    for (0..count) |_| try tracks.appendSlice(l.a, ar.tracks);
    try tracks.appendSlice(l.a, list.tracks[@min(ar.at, list.tracks.len)..]);
    return .{ .tracks = tracks.items, .names = list.names, .repeat_at = ar.at, .repeat_added = count * @as(u32, @intCast(ar.tracks.len)) };
}

/// A placement's start line (0-based index) and span on one axis, or
/// null for automatic.
const Span = struct { start: ?i64, span: u32 };

fn resolvePlacement(start: style.GridLine, end: style.GridLine, ax: *const Axis, areas: []const style.GridArea, rows: bool) Span {
    const n_lines: i64 = @intCast(ax.tracks.len + 1);
    const lineOf = struct {
        fn f(g: style.GridLine, a: *const Axis, ar: []const style.GridArea, is_rows: bool, is_end: bool, lines: i64) ?i64 {
            switch (g) {
                .line => |n| {
                    if (n > 0) return @as(i64, a.line(@intCast(n))) - 1;
                    return lines + n; // -1 is the last line
                },
                .name => |nm| {
                    for (ar) |area| if (std.mem.eql(u8, area.name, nm)) {
                        return if (is_rows) (if (is_end) area.row1 else area.row0) else (if (is_end) area.col1 else area.col0);
                    };
                    // `name-start` / `name-end` lines, then the name itself.
                    const suffix: []const u8 = if (is_end) "-end" else "-start";
                    for (a.names) |ln| {
                        if (ln.name.len == nm.len + suffix.len and std.mem.startsWith(u8, ln.name, nm) and std.mem.eql(u8, ln.name[nm.len..], suffix)) return @as(i64, a.line(ln.line)) - 1;
                    }
                    for (a.names) |ln| if (std.mem.eql(u8, ln.name, nm)) return @as(i64, a.line(ln.line)) - 1;
                    return null;
                },
                else => return null,
            }
        }
    }.f;
    const s = lineOf(start, ax, areas, rows, false, n_lines);
    const e = lineOf(end, ax, areas, rows, true, n_lines);
    if (s != null and e != null) {
        const lo = @min(s.?, e.?);
        const hi = @max(s.?, e.?);
        return .{ .start = lo, .span = @intCast(@max(1, hi - lo)) };
    }
    if (s) |sv| return .{ .start = sv, .span = if (end == .span) end.span else 1 };
    if (e) |ev| {
        const sp: u32 = if (start == .span) start.span else 1;
        return .{ .start = ev - sp, .span = sp };
    }
    const sp: u32 = if (start == .span) start.span else if (end == .span) end.span else 1;
    return .{ .start = null, .span = sp };
}

/// Place a grid's items: definite placements first, then the rest by
/// the auto-placement cursor (row by row, or column by column). The
/// grid grows implicit tracks as they are needed.
fn placeGridItems(l: *Layout, id: BoxId, cols: *const Axis, rows: *const Axis) Error!struct { items: []GridItem, ncols: u32, nrows: u32 } {
    const st = l.get(id).style;
    const column_flow = st.grid_auto_flow.column;
    var items: std.ArrayList(GridItem) = .empty;
    var pending: std.ArrayList(struct { box: BoxId, r: Span, c: Span }) = .empty;
    var ncols: i64 = @intCast(cols.tracks.len);
    var nrows: i64 = @intCast(rows.tracks.len);
    var min_col: i64 = 0;
    var min_row: i64 = 0;
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.isPositioned()) {
            try addAbsoluteAt(l, c, .{ .anchor = id });
            continue;
        }
        const gp = cb.style.grid_place;
        const r = resolvePlacement(gp[0], gp[2], rows, st.grid_template_areas, true);
        const k = resolvePlacement(gp[1], gp[3], cols, st.grid_template_areas, false);
        try pending.append(l.a, .{ .box = c, .r = r, .c = k });
        if (r.start) |sv| {
            nrows = @max(nrows, sv + r.span);
            min_row = @min(min_row, sv);
        } else nrows = @max(nrows, r.span);
        if (k.start) |sv| {
            ncols = @max(ncols, sv + k.span);
            min_col = @min(min_col, sv);
        } else ncols = @max(ncols, k.span);
    }
    // Lines before the explicit grid (negative indexes) shift it.
    const shift_c: i64 = -min_col;
    const shift_r: i64 = -min_row;
    ncols += shift_c;
    nrows += shift_r;
    if (ncols < 1) ncols = 1;
    // Occupancy, grown as rows (or columns) are added.
    var occ: std.ArrayList(bool) = .empty;
    const major_len: usize = @intCast(if (column_flow) nrows else ncols);
    const Grow = struct {
        fn ensure(a: std.mem.Allocator, o: *std.ArrayList(bool), lines: usize, width: usize) Error!void {
            while (o.items.len < lines * width) try o.append(a, false);
        }
    };
    const width: usize = @max(1, major_len);
    const mark = struct {
        fn f(a: std.mem.Allocator, o: *std.ArrayList(bool), w: usize, minor0: usize, minor_span: usize, major0: usize, major_span: usize) Error!void {
            try Grow.ensure(a, o, minor0 + minor_span, w);
            for (minor0..minor0 + minor_span) |mi| for (major0..@min(w, major0 + major_span)) |ma| {
                o.items[mi * w + ma] = true;
            };
        }
        fn free(o: *const std.ArrayList(bool), w: usize, minor0: usize, minor_span: usize, major0: usize, major_span: usize) bool {
            if (major0 + major_span > w) return false;
            for (minor0..minor0 + minor_span) |mi| for (major0..major0 + major_span) |ma| {
                const idx = mi * w + ma;
                if (idx < o.items.len and o.items[idx]) return false;
            };
            return true;
        }
    };
    // Definite on both axes first.
    for (pending.items) |p| if (p.r.start != null and p.c.start != null) {
        const r0: usize = @intCast(p.r.start.? + shift_r);
        const c0: usize = @intCast(p.c.start.? + shift_c);
        try items.append(l.a, .{ .box = p.box, .row0 = @intCast(r0), .row1 = @intCast(r0 + p.r.span), .col0 = @intCast(c0), .col1 = @intCast(c0 + p.c.span) });
        if (column_flow) try mark.f(l.a, &occ, width, c0, p.c.span, r0, p.r.span) else try mark.f(l.a, &occ, width, r0, p.r.span, c0, p.c.span);
    };
    // Then the rest, in order, by the cursor.
    var cur_minor: usize = 0;
    var cur_major: usize = 0;
    for (pending.items) |p| {
        if (p.r.start != null and p.c.start != null) continue;
        const major_fixed: ?i64 = if (column_flow) p.r.start else p.c.start;
        const minor_fixed: ?i64 = if (column_flow) p.c.start else p.r.start;
        const major_span: usize = @min(width, @as(usize, if (column_flow) p.r.span else p.c.span));
        const minor_span: usize = if (column_flow) p.c.span else p.r.span;
        var mi: usize = if (minor_fixed) |v| @intCast(v + (if (column_flow) shift_c else shift_r)) else if (st.grid_auto_flow.dense) 0 else cur_minor;
        var ma: usize = if (major_fixed) |v| @intCast(v + (if (column_flow) shift_r else shift_c)) else if (st.grid_auto_flow.dense or minor_fixed != null) 0 else cur_major;
        var guard: usize = 0;
        while (guard < 100000) : (guard += 1) {
            if (major_fixed != null) {
                if (mark.free(&occ, width, mi, minor_span, ma, major_span)) break;
                mi += 1;
                continue;
            }
            if (ma + major_span <= width and mark.free(&occ, width, mi, minor_span, ma, major_span)) break;
            ma += 1;
            if (ma + major_span > width) {
                if (minor_fixed != null) {
                    // A fixed row with no room left: past the end.
                    ma = 0;
                    mi += 0;
                    if (guard > width) break;
                    continue;
                }
                ma = 0;
                mi += 1;
            }
        }
        try mark.f(l.a, &occ, width, mi, minor_span, ma, major_span);
        if (major_fixed == null and minor_fixed == null) {
            cur_minor = mi;
            cur_major = ma + major_span;
        }
        const r0 = if (column_flow) ma else mi;
        const c0 = if (column_flow) mi else ma;
        const rs = if (column_flow) major_span else minor_span;
        const cs = if (column_flow) minor_span else major_span;
        try items.append(l.a, .{ .box = p.box, .row0 = @intCast(r0), .row1 = @intCast(r0 + rs), .col0 = @intCast(c0), .col1 = @intCast(c0 + cs) });
    }
    var nr: u32 = @intCast(nrows);
    var nc: u32 = @intCast(ncols);
    for (items.items) |it| {
        nr = @max(nr, it.row1);
        nc = @max(nc, it.col1);
    }
    return .{ .items = items.items, .ncols = nc, .nrows = nr };
}

/// The track sizing algorithm (§12), simplified: fixed tracks at their
/// size; intrinsic ones from their items' contributions (`contrib`
/// gives an item's min and max on this axis), spanning items spread
/// over what they span; free space grows tracks to their limits, then
/// `fr` tracks share what is left (with no `fr` track, `auto` tracks
/// stretch to fill it). `avail` null sizes for max-content.
/// An item's minimum contribution to an `auto` minimum track (CSS Grid
/// §11.5): its min size when one is given, else its automatic minimum —
/// none for a scroll container (§6.6), else its content's min-content
/// size. An accordion's `grid-template-rows: 0fr` over an
/// `overflow: hidden` body is a collapsed row, not the body's height.
/// (A `min-width: 0` reads as `auto` here, as for flex items: the cascade
/// keeps no `auto` for min sizes.)
fn gridMinContribution(l: *Layout, it: GridItem, rows: bool, content_min: f64) f64 {
    const b = l.get(it.box);
    const st = b.style;
    const min = if (rows) st.min_height else st.min_width;
    const pb = if (rows) verticalExtras(b) else horizontalExtras(b);
    const margins = if (rows) b.margin[0] + b.margin[2] else b.margin[1] + b.margin[3];
    const extras = pb + margins;
    if (min == .px and min.px > 0) return min.px + margins + (if (st.box_sizing == .border_box) 0 else pb);
    const overflow = if (rows) st.overflow_y else st.overflow_x;
    if (overflow != .visible) return extras;
    return content_min;
}

fn sizeTracks(l: *Layout, tracks_in: []const style.Track, count: u32, auto_track: style.Track, items: []const GridItem, rows: bool, avail: ?f64, gap: f64, contrib: *const fn (l: *Layout, it: GridItem) Error!Widths, stretch_auto: bool) Error![]f64 {
    const n: usize = count;
    const base = try l.a.alloc(f64, n);
    const limit = try l.a.alloc(f64, n);
    const tracks = try l.a.alloc(style.Track, n);
    // A flexible track's items' max-content contributions: what an fr
    // is when the room is indefinite (§12.7.1).
    const want = try l.a.alloc(f64, n);
    @memset(want, 0);
    for (0..n) |k| tracks[k] = if (k < tracks_in.len) tracks_in[k] else auto_track;
    for (tracks, 0..) |t, k| {
        base[k] = fixedTrackSize(t.min, avail) orelse 0;
        limit[k] = switch (t.max) {
            .px, .percent => fixedTrackSize(t.max, avail) orelse std.math.inf(f64),
            .fr => std.math.inf(f64),
            else => -1, // from the items
        };
    }
    const isFlex = struct {
        fn f(t: style.Track) bool {
            return t.max == .fr;
        }
    }.f;
    // Contributions, one-track items first.
    for ([_]bool{ false, true }) |spanning| for (items) |it| {
        const a0: usize = if (rows) it.row0 else it.col0;
        const a1: usize = if (rows) it.row1 else it.col1;
        if ((a1 - a0 > 1) != spanning) continue;
        var any_flex = false;
        for (a0..a1) |k| if (isFlex(tracks[k])) {
            any_flex = true;
        };
        const cw = try contrib(l, it);
        const gaps = gap * @as(f64, @floatFromInt(a1 - a0 - 1));
        if (!spanning) {
            const k = a0;
            const t = tracks[k];
            switch (t.min) {
                .auto => base[k] = @max(base[k], gridMinContribution(l, it, rows, cw.min)),
                .min_content => base[k] = @max(base[k], cw.min),
                .max_content => base[k] = @max(base[k], cw.max),
                else => {},
            }
            if (isFlex(t)) want[k] = @max(want[k], cw.max);
            // A flexible track's automatic minimum is the content's.
            switch (t.max) {
                .auto, .max_content => limit[k] = @max(limit[k], cw.max),
                .min_content => limit[k] = @max(limit[k], cw.min),
                else => {},
            }
            continue;
        }
        // Spanning: the excess over what the tracks have, spread over
        // the intrinsic ones among them (the flexible ones when any).
        var have: f64 = gaps;
        var have_lim: f64 = gaps;
        var intrinsic: usize = 0;
        for (a0..a1) |k| {
            have += base[k];
            have_lim += if (limit[k] < 0) base[k] else if (std.math.isInf(limit[k])) base[k] else limit[k];
            const t = tracks[k];
            if ((any_flex and isFlex(t)) or (!any_flex and (t.min == .auto or t.min == .min_content or t.min == .max_content))) intrinsic += 1;
        }
        if (intrinsic == 0) continue;
        const nf: f64 = @floatFromInt(intrinsic);
        for (a0..a1) |k| {
            const t = tracks[k];
            if (!((any_flex and isFlex(t)) or (!any_flex and (t.min == .auto or t.min == .min_content or t.min == .max_content)))) continue;
            if (cw.min > have) base[k] += (cw.min - have) / nf;
            if (!any_flex and cw.max > have_lim and limit[k] >= 0 and !std.math.isInf(limit[k])) limit[k] += (cw.max - have_lim) / nf;
            if (!any_flex and limit[k] < 0) limit[k] = @max(0, base[k]);
        }
    };
    for (0..n) |k| {
        if (limit[k] < 0) limit[k] = base[k];
        if (!std.math.isInf(limit[k])) limit[k] = @max(limit[k], base[k]);
    }
    const gaps_total = gap * @as(f64, @floatFromInt(if (n > 0) n - 1 else 0));
    var sum: f64 = gaps_total;
    for (base) |b| sum += b;
    const room: ?f64 = if (avail) |a| a - sum else null;
    // Grow toward the limits.
    if (room == null) {
        for (0..n) |k| if (!isFlex(tracks[k]) and !std.math.isInf(limit[k])) {
            base[k] = limit[k];
        };
    } else if (room.? > 0) {
        var free = room.?;
        var rounds: usize = 0;
        while (free > 0.01 and rounds < 8) : (rounds += 1) {
            var growable: usize = 0;
            for (0..n) |k| if (!isFlex(tracks[k]) and base[k] < limit[k]) {
                growable += 1;
            };
            if (growable == 0) break;
            const share = free / @as(f64, @floatFromInt(growable));
            for (0..n) |k| if (!isFlex(tracks[k]) and base[k] < limit[k]) {
                const g = @min(share, limit[k] - base[k]);
                base[k] += g;
                free -= g;
            };
        }
    }
    // Flexible tracks share what is left.
    var flex_sum: f64 = 0;
    for (tracks) |t| if (isFlex(t)) {
        flex_sum += t.max.fr;
    };
    if (flex_sum > 0) {
        var inflexible = try l.a.alloc(bool, n);
        @memset(inflexible, false);
        if (avail) |a| {
            var rounds: usize = 0;
            while (rounds < 8) : (rounds += 1) {
                var left: f64 = a - gaps_total;
                var fs: f64 = 0;
                for (0..n) |k| {
                    if (isFlex(tracks[k]) and !inflexible[k]) fs += tracks[k].max.fr else left -= base[k];
                }
                if (fs <= 0) break;
                const unit = @max(0, left) / @max(1, fs);
                var changed = false;
                for (0..n) |k| if (isFlex(tracks[k]) and !inflexible[k] and base[k] > unit * tracks[k].max.fr) {
                    inflexible[k] = true;
                    changed = true;
                };
                if (!changed) {
                    for (0..n) |k| if (isFlex(tracks[k]) and !inflexible[k]) {
                        base[k] = unit * tracks[k].max.fr;
                    };
                    break;
                }
            }
        } else {
            // Max-content: the fr unit that gives every flexible track
            // its content.
            var unit: f64 = 0;
            for (0..n) |k| if (isFlex(tracks[k]) and tracks[k].max.fr > 0) {
                const f = tracks[k].max.fr;
                unit = @max(unit, if (f > 1) base[k] / f else base[k]);
                unit = @max(unit, want[k] / @max(1, f));
            };
            for (0..n) |k| if (isFlex(tracks[k])) {
                base[k] = @max(base[k], unit * tracks[k].max.fr);
            };
        }
    } else if (stretch_auto) if (avail) |a| {
        // No flexible track: `auto` ones stretch into the rest.
        var total: f64 = gaps_total;
        for (base) |b| total += b;
        var autos: usize = 0;
        for (tracks) |t| if (t.max == .auto) {
            autos += 1;
        };
        if (autos > 0 and a > total) for (0..n) |k| if (tracks[k].max == .auto) {
            base[k] += (a - total) / @as(f64, @floatFromInt(autos));
        };
    };
    return base;
}

fn colContrib(l: *Layout, it: GridItem) Error!Widths {
    const cb = l.box(it.box);
    const pw = try preferredWidths(l, it.box);
    const m = (resolveLA(cb.style.margin[1], 0) orelse 0) + (resolveLA(cb.style.margin[3], 0) orelse 0);
    return .{ .min = pw.min + m, .max = pw.max + m };
}

fn rowContrib(l: *Layout, it: GridItem) Error!Widths {
    // Laid out at its column width already: its margin box height.
    const cb = l.get(it.box);
    const h = cb.h + cb.margin[0] + cb.margin[2];
    return .{ .min = h, .max = h };
}

fn gridWidths(l: *Layout, id: BoxId) Error!Widths {
    const st = l.get(id).style;
    const gap = resolveLP(st.column_gap, 0);
    const cols = try expandAxis(l, st.grid_template_columns, null, gap);
    const rows = try expandAxis(l, st.grid_template_rows, null, resolveLP(st.row_gap, 0));
    const placed = try placeGridItems(l, id, &cols, &rows);
    const max = try sizeTracks(l, cols.tracks, placed.ncols, st.grid_auto_columns, placed.items, false, null, gap, colContrib, false);
    const min = try sizeTracks(l, cols.tracks, placed.ncols, st.grid_auto_columns, placed.items, false, 0, gap, colContrib, false);
    const gaps = gap * @as(f64, @floatFromInt(if (placed.ncols > 0) placed.ncols - 1 else 0));
    var out: Widths = .{ .min = gaps, .max = gaps };
    for (min) |x| out.min += x;
    for (max) |x| out.max += x;
    out.max = @max(out.max, out.min);
    return out;
}

/// Lay a grid container's items out in its content box; returns the
/// content height.
fn layoutGridContents(l: *Layout, id: BoxId, cb_w: f64) Error!f64 {
    _ = cb_w;
    const g = l.get(id);
    const st = g.style;
    const content_x = g.contentX();
    const content_y = g.contentY();
    const content_w = g.contentW();
    const col_gap = resolveLP(st.column_gap, content_w);
    const row_gap = resolveLP(st.row_gap, content_w);
    const parent_h: ?f64 = if (g.parent) |p| definiteContentH(l, p) else null;
    var definite_h: ?f64 = null;
    if (st.height == .px) definite_h = st.height.px - (if (st.box_sizing == .border_box) verticalExtras(g) else 0);
    if ((st.height == .percent or st.height == .calc) and parent_h != null) definite_h = resolveLA(st.height, parent_h.?).? - (if (st.box_sizing == .border_box) verticalExtras(g) else 0);
    if (g.stretched_h) |h| definite_h = h;
    const cols = try expandAxis(l, st.grid_template_columns, content_w, col_gap);
    const rows = try expandAxis(l, st.grid_template_rows, definite_h, row_gap);
    const placed = try placeGridItems(l, id, &cols, &rows);
    const widths = try sizeTracks(l, cols.tracks, placed.ncols, st.grid_auto_columns, placed.items, false, content_w, col_gap, colContrib, true);
    // `auto-fit`: empty repeated tracks collapse.
    if (st.grid_template_columns.auto_repeat) |ar| if (ar.fit) {
        for (cols.repeat_at..cols.repeat_at + cols.repeat_added) |k| {
            if (k >= widths.len) break;
            var used = false;
            for (placed.items) |it| if (it.col0 <= k and k < it.col1) {
                used = true;
            };
            if (!used) widths[k] = 0;
        }
    };
    const col_x = try l.a.alloc(f64, placed.ncols + 1);
    // `justify-content` over the tracks when they leave room.
    var used_w: f64 = col_gap * @as(f64, @floatFromInt(if (placed.ncols > 0) placed.ncols - 1 else 0));
    for (widths) |w| used_w += w;
    const spare_w = @max(0, content_w - used_w);
    var x0 = content_x;
    var between: f64 = 0;
    switch (st.justify_content) {
        .center => x0 += spare_w / 2,
        .flex_end, .end => x0 += spare_w,
        .space_between => if (placed.ncols > 1) {
            between = spare_w / @as(f64, @floatFromInt(placed.ncols - 1));
        },
        .space_around => if (placed.ncols > 0) {
            between = spare_w / @as(f64, @floatFromInt(placed.ncols));
            x0 += between / 2;
        },
        .space_evenly => if (placed.ncols > 0) {
            between = spare_w / @as(f64, @floatFromInt(placed.ncols + 1));
            x0 += between;
        },
        else => {},
    }
    col_x[0] = x0;
    for (0..placed.ncols) |k| col_x[k + 1] = col_x[k] + widths[k] + col_gap + between;
    // Each item laid out at its area's width (or its own, aligned).
    for (placed.items) |it| {
        const cb = l.box(it.box);
        const margins = resolveEdges(cb, content_w);
        cb.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
        const area_w = col_x[it.col1] - col_gap - between - col_x[it.col0];
        const extras = horizontalExtras(cb);
        const justify: style.AlignSelf = if (cb.style.justify_self != .auto) cb.style.justify_self else switch (st.justify_items) {
            .stretch, .normal => .stretch,
            .center => .center,
            .end, .flex_end, .self_end, .right => .end,
            else => .start,
        };
        const auto_margins = margins[1] == null or margins[3] == null;
        var w: f64 = undefined;
        if (resolveLA(cb.style.width, area_w)) |sw| {
            w = constrainWidth(cb, if (cb.style.box_sizing == .border_box) sw - extras else sw, area_w);
        } else if (isReplacedBox(l, cb)) {
            w = replacedSize(l, it.box, area_w)[0];
        } else if ((justify == .stretch or justify == .normal) and !auto_margins) {
            w = constrainWidth(cb, @max(0, area_w - cb.margin[1] - cb.margin[3] - extras), area_w);
        } else {
            // Shrink-to-fit in the area (preferred widths are border-box).
            const pw = try preferredWidths(l, it.box);
            const room = area_w - cb.margin[1] - cb.margin[3] - extras;
            w = constrainWidth(cb, @min(@max(pw.min - extras, room), pw.max - extras), area_w);
        }
        const free_w = @max(0, area_w - cb.margin[1] - cb.margin[3] - extras - w);
        var dx: f64 = 0;
        if (auto_margins) {
            if (margins[1] == null and margins[3] == null) dx = free_w / 2 else if (margins[3] == null) dx = free_w;
        } else switch (justify) {
            .center => dx = free_w / 2,
            .end, .flex_end, .self_end, .right => dx = free_w,
            else => {},
        }
        // A right-to-left grid's first column is at its right (CSS Grid
        // §5.1: columns run in the inline direction): the area and the
        // item's place in it mirrored in the content box.
        // Measured afresh: a stretch from an earlier pass is not this one's.
        cb.stretched_h = null;
        if (st.direction == .rtl) {
            const outer = w + extras + cb.margin[1] + cb.margin[3];
            const area_x = 2 * content_x + content_w - col_x[it.col0] - area_w;
            try layoutFlexItem(l, it.box, area_x + (area_w - outer - dx), 0, w, null);
        } else try layoutFlexItem(l, it.box, col_x[it.col0] + dx, 0, w, null);
    }
    const heights = try sizeTracks(l, rows.tracks, placed.nrows, st.grid_auto_rows, placed.items, true, definite_h, row_gap, rowContrib, definite_h != null);
    const row_y = try l.a.alloc(f64, placed.nrows + 1);
    row_y[0] = content_y;
    for (0..placed.nrows) |k| row_y[k + 1] = row_y[k] + heights[k] + row_gap;
    // Items into their rows, stretched or aligned.
    for (placed.items) |it| {
        const cb = l.box(it.box);
        const area_h = row_y[it.row1] - row_gap - row_y[it.row0];
        const alignment: style.AlignSelf = if (cb.style.align_self != .auto) cb.style.align_self else switch (st.align_items) {
            .stretch, .normal => .stretch,
            .center => .center,
            .end, .flex_end, .self_end => .end,
            else => .start,
        };
        const outer_h = cb.h + cb.margin[0] + cb.margin[2];
        var dy: f64 = 0;
        if ((alignment == .stretch or alignment == .normal) and cb.style.height == .auto and !isReplacedBox(l, cb)) {
            // The area's height, clamped by the item's max-height (CSS
            // Box Alignment 3 §6.1, `stretch`: "subject to min/max"):
            // Reddit's sticky right rail, `max-height: calc(100vh -
            // 56px)`, ran the whole height of the feed's row.
            var want = area_h - cb.margin[0] - cb.margin[2];
            const bs = if (cb.style.box_sizing == .border_box) 0 else verticalExtras(cb);
            switch (cb.style.max_height) {
                .none => {},
                .px => |x| want = @min(want, x + bs),
                .percent => |pc| want = @min(want, area_h * pc / 100 + bs),
                .calc => |m| want = @min(want, m.of(area_h) + bs),
            }
            // Not below its content, its automatic minimum — unless it is
            // a scroll container, whose automatic minimum is none (CSS
            // Grid §6.6): an accordion's `overflow: hidden` body in a
            // `0fr` row is 0 tall and clips what it holds.
            const min_px: f64 = if (cb.style.min_height == .px) cb.style.min_height.px else 0;
            const floor_h = if (cb.style.overflow_y != .visible) @max(verticalExtras(cb), min_px + bs) else cb.h;
            const h = @max(floor_h, want);
            if (h != cb.h) {
                // Definite at that height for its contents: a column of
                // flex items grows into it, percentages resolve.
                const inner = @max(0, h - verticalExtras(cb));
                if (isFlexContainer(cb) or isGridContainer(cb) or percentHeightInside(l, it.box)) {
                    l.box(it.box).stretched_h = inner;
                    try layoutFlexItem(l, it.box, cb.x - cb.margin[3], cb.y - cb.margin[0], cb.contentW(), inner);
                }
                l.box(it.box).h = h;
            }
        } else switch (alignment) {
            .center => dy = (area_h - outer_h) / 2,
            .end, .flex_end, .self_end => dy = area_h - outer_h,
            else => {},
        }
        // Fetched again: a layout above may have grown the box list.
        const nb = l.get(it.box);
        try moveBox(l, it.box, 0, row_y[it.row0] + nb.margin[0] + dy - nb.y);
    }
    const total = if (placed.nrows > 0) row_y[placed.nrows] - row_gap - content_y else 0;
    return @max(0, total);
}

// ------------------------------------------------------------ tables

fn isTableBox(b: *const Box) bool {
    return (b.kind == .block or b.kind == .inline_block) and (b.style.display == .table or b.style.display == .inline_table);
}

fn isRowGroupDisplay(d: style.Display) bool {
    return d == .table_row_group or d == .table_header_group or d == .table_footer_group;
}

fn isTablePart(d: style.Display) bool {
    return isRowGroupDisplay(d) or d == .table_row or d == .table_cell or d == .table_caption;
}

/// CSS 2.1 §17.2.1, the common cases: inside a table, a row group or a
/// row, whitespace between the parts is nothing; a run of cells outside
/// a row gets an anonymous row; a run of table parts outside a table
/// gets an anonymous table (so `display: table-cell` columns lay out
/// side by side).
fn fixTableParts(l: *Layout, id: BoxId) Error!void {
    const d = l.get(id).style.display;
    const in_table = d == .table or d == .inline_table;
    const in_group = isRowGroupDisplay(d);
    const in_row = d == .table_row;
    var any_part = false;
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.kind != .text and isTablePart(cb.style.display)) any_part = true;
    }
    if (!any_part and !in_table and !in_group and !in_row) return;
    // (Copied only now: every block container came here, and a copy of
    // each one's children was a fifth of building the boxes.)
    const old = try l.a.dupe(BoxId, l.get(id).children.items);
    var out: std.ArrayList(BoxId) = .empty;
    var run: ?BoxId = null; // the anonymous wrapper being filled
    for (old) |c| {
        const cb = l.get(c);
        const cd = cb.style.display;
        const is_part = cb.kind != .text and !cb.isOutOfFlow() and isTablePart(cd);
        if ((in_table or in_group or in_row) and cb.kind == .text and isBlank(cb.text)) continue;
        var wrap_as: ?style.Display = null;
        if (in_row) {
            // Everything in a row is a cell.
            if (!(is_part and cd == .table_cell)) wrap_as = .table_cell;
        } else if (in_table or in_group) {
            if (is_part and cd == .table_cell) wrap_as = .table_row;
            if (!is_part) wrap_as = .table_row;
        } else if (is_part) {
            wrap_as = .table;
        }
        if (wrap_as) |wd| {
            if (run) |r| if (l.get(r).style.display == wd) {
                try l.box(r).children.append(l.a, c);
                l.box(c).parent = r;
                continue;
            };
            const st = try l.a.create(style.Computed);
            st.* = style.anonymous(l.get(id).style);
            st.display = wd;
            if (wd == .table) {
                st.border_spacing_x = 0;
                st.border_spacing_y = 0;
            }
            try l.boxes.append(l.a, .{ .kind = .block, .node = null, .style = st, .parent = id });
            const nid: BoxId = @intCast(l.boxes.len - 1);
            try l.box(nid).children.append(l.a, c);
            l.box(c).parent = nid;
            try out.append(l.a, nid);
            run = nid;
        } else {
            run = null;
            try out.append(l.a, c);
        }
    }
    l.box(id).children = out;
    // A new wrapper's own contents need the same fix-up (a cell wrapped
    // into a row wrapped into a table), and a cell made of text is a
    // block of inline content.
    for (out.items) |c| if (l.get(c).node == null and l.get(c).kind == .block) {
        try fixTableParts(l, c);
        try wrapInlines(l, c);
    };
}

const TableCell = struct { box: BoxId, row: u32, col: u32, rows: u32, cols: u32 };

const TableGrid = struct {
    rows: []BoxId,
    cells: []TableCell,
    ncols: u32,
    captions: []BoxId,
    spacing_x: f64,
    spacing_y: f64,
};

fn spanAttr(l: *const Layout, node: ?NodeId, name: []const u8) u32 {
    const n = node orelse return 1;
    const v = attrNumber(l.doc, n, name) orelse return 1;
    return @intFromFloat(std.math.clamp(@floor(v), 0, 1000));
}

/// The table's rows in visual order (header groups, then bodies and
/// bare rows, then footers) and its cells placed in slots by their
/// spans.
fn tableGrid(l: *Layout, id: BoxId) Error!TableGrid {
    const b = l.get(id);
    var heads: std.ArrayList(BoxId) = .empty;
    var bodies: std.ArrayList(BoxId) = .empty;
    var feet: std.ArrayList(BoxId) = .empty;
    var captions: std.ArrayList(BoxId) = .empty;
    for (b.children.items) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow()) continue;
        switch (cb.style.display) {
            .table_caption => try captions.append(l.a, c),
            .table_header_group, .table_footer_group, .table_row_group => {
                const list = if (cb.style.display == .table_header_group) &heads else if (cb.style.display == .table_footer_group) &feet else &bodies;
                for (cb.children.items) |r| if (l.get(r).style.display == .table_row) try list.append(l.a, r);
            },
            .table_row => try bodies.append(l.a, c),
            else => {},
        }
    }
    var rows: std.ArrayList(BoxId) = .empty;
    try rows.appendSlice(l.a, heads.items);
    try rows.appendSlice(l.a, bodies.items);
    try rows.appendSlice(l.a, feet.items);
    // Slots taken by row spans from rows above, per column.
    var busy: std.ArrayList(u32) = .empty; // rows still covered, by column
    var cells: std.ArrayList(TableCell) = .empty;
    var ncols: u32 = 0;
    const nrows: u32 = @intCast(rows.items.len);
    for (rows.items, 0..) |r, ri| {
        var col: u32 = 0;
        for (l.get(r).children.items) |c| {
            const cb = l.get(c);
            if (cb.isOutOfFlow() or cb.style.display != .table_cell) continue;
            while (col < busy.items.len and busy.items[col] > 0) col += 1;
            const cs = @max(1, spanAttr(l, cb.node, "colspan"));
            var rs = spanAttr(l, cb.node, "rowspan");
            if (rs == 0) rs = nrows - @as(u32, @intCast(ri));
            rs = @max(1, @min(rs, nrows - @as(u32, @intCast(ri))));
            try cells.append(l.a, .{ .box = c, .row = @intCast(ri), .col = col, .rows = rs, .cols = cs });
            while (busy.items.len < col + cs) try busy.append(l.a, 0);
            for (col..col + cs) |k| busy.items[k] = @max(busy.items[k], rs);
            col += cs;
            ncols = @max(ncols, col);
        }
        // A row ends: every span covers one row fewer.
        for (busy.items) |*v| v.* -|= 1;
    }
    const collapse = b.style.border_collapse == .collapse;
    return .{
        .rows = rows.items,
        .cells = cells.items,
        .ncols = ncols,
        .captions = captions.items,
        .spacing_x = if (collapse) 0 else b.style.border_spacing_x,
        .spacing_y = if (collapse) 0 else b.style.border_spacing_y,
    };
}

/// Per column: the minimum and maximum widths, and the percentage of
/// the table its cells ask for (0: none).
const ColumnWidths = struct { min: []f64, max: []f64, pct: []f64 };

/// Each column's minimum and maximum width from its cells' (a cell's
/// fixed width raises both), a spanning cell's excess spread over the
/// columns it spans.
fn columnWidths(l: *Layout, g: TableGrid) Error!ColumnWidths {
    const min = try l.a.alloc(f64, g.ncols);
    const max = try l.a.alloc(f64, g.ncols);
    const pct = try l.a.alloc(f64, g.ncols);
    @memset(min, 0);
    @memset(max, 0);
    @memset(pct, 0);
    for ([_]bool{ false, true }) |spanning| for (g.cells) |c| {
        if ((c.cols > 1) != spanning) continue;
        const cb = l.box(c.box);
        const pw = try preferredWidths(l, c.box);
        var cmin = pw.min;
        var cmax = @max(pw.max, pw.min);
        if (cb.style.width == .px) {
            const w = if (cb.style.box_sizing == .border_box) cb.style.width.px else cb.style.width.px + horizontalExtras(cb);
            cmin = @max(cmin, @min(w, cmax));
            cmax = @max(cmin, w);
        }
        if (cb.style.width == .percent and c.cols == 1) pct[c.col] = @max(pct[c.col], cb.style.width.percent);
        const span_space = g.spacing_x * @as(f64, @floatFromInt(c.cols - 1));
        var have_min: f64 = span_space;
        var have_max: f64 = span_space;
        for (c.col..c.col + c.cols) |k| {
            have_min += min[k];
            have_max += max[k];
        }
        const n: f64 = @floatFromInt(c.cols);
        if (cmin > have_min) for (c.col..c.col + c.cols) |k| {
            min[k] += (cmin - have_min) / n;
        };
        if (cmax > have_max) for (c.col..c.col + c.cols) |k| {
            max[k] += (cmax - have_max) / n;
        };
        for (c.col..c.col + c.cols) |k| max[k] = @max(max[k], min[k]);
    };
    return .{ .min = min, .max = max, .pct = pct };
}

/// What a table's columns are made of, for the host's `webshot`
/// (`WEBSHOT_TABLE=box`): every cell's min and max, then the columns'.
pub fn debugTableColumns(l: *Layout, id: BoxId) Error!void {
    const g = try tableGrid(l, id);
    for (g.cells) |c| {
        const pw = try preferredWidths(l, c.box);
        std.debug.print("  cell box {d} col {d} span {d}: min {d:.1} max {d:.1}\n", .{ c.box, c.col, c.cols, pw.min, pw.max });
    }
    const cw = try columnWidths(l, g);
    for (cw.min, cw.max, 0..) |a, b, k| std.debug.print("  column {d}: min {d:.1} max {d:.1}\n", .{ k, a, b });
}

/// Column widths for `avail`: percentage columns take their share (at
/// least their minimum) first; the rest share what is left between their
/// minimum and maximum, or past the maximum by it.
fn distributeColumns(cw: ColumnWidths, avail: f64, out: []f64) void {
    const n = out.len;
    var sum_pct: f64 = 0;
    for (cw.pct) |x| sum_pct += x;
    const pct_scale: f64 = if (sum_pct > 100) 100 / sum_pct else 1;
    var used: f64 = 0;
    var sum_min: f64 = 0;
    var sum_max: f64 = 0;
    var free_cols: usize = 0;
    for (0..n) |k| {
        if (cw.pct[k] > 0) {
            out[k] = @max(cw.min[k], avail * cw.pct[k] * pct_scale / 100);
            used += out[k];
        } else {
            sum_min += cw.min[k];
            sum_max += cw.max[k];
            free_cols += 1;
        }
    }
    const left = @max(0, avail - used);
    if (free_cols == 0) {
        // Only percentage columns: what is left goes to them by share.
        if (used > 0 and left > 0) for (0..n) |k| {
            out[k] += left * out[k] / used;
        };
        return;
    }
    for (0..n) |k| {
        if (cw.pct[k] > 0) continue;
        if (sum_max <= left) {
            const extra = left - sum_max;
            out[k] = cw.max[k] + if (sum_max > 0) extra * cw.max[k] / sum_max else extra / @as(f64, @floatFromInt(free_cols));
        } else if (sum_min >= left) {
            out[k] = cw.min[k];
        } else {
            out[k] = cw.min[k] + (cw.max[k] - cw.min[k]) * (left - sum_min) / (sum_max - sum_min);
        }
    }
}

/// A table's minimum and maximum border-box widths (its columns, the
/// spacing and its own edges; a caption can widen it).
fn tableWidths(l: *Layout, id: BoxId) Error!Widths {
    const g = try tableGrid(l, id);
    const cw = try columnWidths(l, g);
    const spacing = g.spacing_x * @as(f64, @floatFromInt(g.ncols + 1));
    var min: f64 = spacing;
    var max: f64 = spacing;
    for (cw.min, cw.max) |a, x| {
        min += a;
        max += x;
    }
    // Percentage columns widen the table until each gets its share and
    // the others their maximum in what is left.
    var sum_pct: f64 = 0;
    var other_max: f64 = 0;
    var need: f64 = max - spacing;
    for (cw.pct, cw.max) |pc, x| {
        if (pc > 0) {
            sum_pct += pc;
            need = @max(need, x * 100 / pc);
        } else other_max += x;
    }
    if (sum_pct > 0 and sum_pct < 100) need = @max(need, other_max * 100 / (100 - sum_pct));
    max = @max(max, need + spacing);
    for (g.captions) |c| {
        const pw = try preferredWidths(l, c);
        min = @max(min, pw.min);
    }
    const extras = horizontalExtras(l.get(id));
    return .{ .min = min + extras, .max = @max(min, max) + extras };
}

/// Lay a table's parts out inside its content box (its width already
/// set): captions on top, columns sized from the cells, each row as
/// tall as its tallest cell, cells aligned in their rows by
/// `vertical-align`. Returns the content height.
fn layoutTableContents(l: *Layout, id: BoxId, cb_w: f64) Error!f64 {
    _ = cb_w;
    const g = try tableGrid(l, id);
    const cw = try columnWidths(l, g);
    // Columns are never narrower than their minimums: a table specified
    // narrower than they need widens to them (and overflows its
    // container, as browsers let it) rather than drawing a border its
    // cells spill past.
    {
        var need: f64 = g.spacing_x * @as(f64, @floatFromInt(g.ncols + 1));
        for (cw.min) |m| need += m;
        const tb = l.box(id);
        if (need > tb.contentW()) tb.w += need - tb.contentW();
    }
    const t = l.get(id);
    const content_x = t.contentX();
    const content_w = t.contentW();
    var y = t.contentY();
    for (g.captions) |c| {
        var bfc: Bfc = .{ .root = c };
        if (l.get(c).laid_out) try purgeSubtree(l, c);
        try layoutBlockAt(l, c, &bfc, content_x, y, content_w);
        const cb = l.get(c);
        y = cb.y + cb.h + cb.margin[2];
    }
    // Column widths into the space the table has.
    const n = g.ncols;
    const widths = try l.a.alloc(f64, n);
    const avail = @max(0, content_w - g.spacing_x * @as(f64, @floatFromInt(n + 1)));
    var sum_min: f64 = 0;
    var sum_max: f64 = 0;
    for (cw.min, cw.max) |a, x| {
        sum_min += a;
        sum_max += x;
    }
    distributeColumns(cw, avail, widths);
    const col_x = try l.a.alloc(f64, n + 1);
    col_x[0] = content_x + g.spacing_x;
    for (0..n) |k| col_x[k + 1] = col_x[k] + widths[k] + g.spacing_x;
    // Every cell laid out at its width (at the top for now), then the
    // rows sized from the cells that end in them.
    const nrows = g.rows.len;
    const row_h = try l.a.alloc(f64, nrows);
    @memset(row_h, 0);
    for (g.rows, 0..) |r, ri| if (l.get(r).style.height == .px) {
        row_h[ri] = l.get(r).style.height.px;
    };
    for (g.cells) |c| {
        if (l.get(c.box).laid_out) try purgeSubtree(l, c.box);
        const cb = l.box(c.box);
        _ = resolveEdges(cb, content_w);
        cb.margin = .{ 0, 0, 0, 0 };
        cb.x = col_x[c.col];
        cb.y = 0;
        cb.w = col_x[c.col + c.cols] - g.spacing_x - col_x[c.col];
        // A right-to-left table's first column is at its right (CSS 2.1
        // §17.5: the columns follow the table's direction).
        if (t.style.direction == .rtl) cb.x = 2 * content_x + content_w - cb.x - cb.w;
        var inner: Bfc = .{ .root = c.box };
        try layoutBlockContents(l, c.box, &inner, cb.w);
        if (c.rows == 1) row_h[c.row] = @max(row_h[c.row], l.get(c.box).h);
    }
    for (g.cells) |c| if (c.rows > 1) {
        var have = g.spacing_y * @as(f64, @floatFromInt(c.rows - 1));
        for (c.row..c.row + c.rows) |k| have += row_h[k];
        const need = l.get(c.box).h;
        if (need > have) row_h[c.row + c.rows - 1] += need - have;
    };
    // Row tops; then each cell moved into place, as tall as its rows,
    // its content aligned in it.
    const row_y = try l.a.alloc(f64, nrows + 1);
    row_y[0] = y + g.spacing_y;
    for (0..nrows) |k| row_y[k + 1] = row_y[k] + row_h[k] + g.spacing_y;
    for (g.cells) |c| {
        const cb = l.box(c.box);
        const top = row_y[c.row];
        const span_h = row_y[c.row + c.rows] - g.spacing_y - top;
        const natural = cb.h;
        const free = @max(0, span_h - natural);
        const offset: f64 = switch (cb.style.vertical_align) {
            .middle => free / 2,
            .bottom => free,
            else => 0,
        };
        try moveBox(l, c.box, 0, top + offset);
        const moved = l.box(c.box);
        moved.y = top;
        moved.h = span_h;
    }
    // The rows and their groups cover what their cells do (for their
    // backgrounds and hit tests).
    for (g.rows, 0..) |r, ri| {
        const rb = l.box(r);
        rb.x = content_x;
        rb.w = content_w;
        rb.y = row_y[ri];
        rb.h = row_h[ri];
        rb.laid_out = true;
    }
    for (t.children.items) |c| {
        const gb = l.box(c);
        if (!isRowGroupDisplay(gb.style.display)) continue;
        var lo: ?f64 = null;
        var hi: f64 = 0;
        for (gb.children.items) |r| {
            const rb = l.get(r);
            if (!rb.laid_out) continue;
            lo = if (lo) |v| @min(v, rb.y) else rb.y;
            hi = @max(hi, rb.y + rb.h);
        }
        gb.x = content_x;
        gb.w = content_w;
        gb.y = lo orelse y;
        gb.h = if (lo) |v| hi - v else 0;
        gb.laid_out = true;
    }
    return row_y[nrows] - t.contentY();
}

// ---------------------------------------------------- intrinsic widths

const Widths = struct { min: f64, max: f64 };

/// A box's widths once measured, in a layout's per-box cache: none is a
/// NaN minimum (16 bytes a box where `?Widths` took 24, twice over).
const MaybeWidths = struct {
    min: f64,
    max: f64,
    const none: MaybeWidths = .{ .min = std.math.nan(f64), .max = 0 };
    fn of(w: Widths) MaybeWidths {
        return .{ .min = w.min, .max = w.max };
    }
    fn get(m: *const MaybeWidths) ?Widths {
        return if (std.math.isNan(m.min)) null else .{ .min = m.min, .max = m.max };
    }
};

/// The min-content and max-content widths of a box's border box.
fn preferredWidths(l: *Layout, id: BoxId) Error!Widths {
    return preferredWidthsOf(l, id, false);
}

/// The widths of the contents alone, a specified `width` ignored: a
/// flex item's automatic minimum is the smaller of this and its size.
fn contentWidths(l: *Layout, id: BoxId) Error!Widths {
    return preferredWidthsOf(l, id, true);
}

/// Nonzero while intrinsic widths are being measured (the engine is
/// single-threaded; a counter, since measurements nest).
var measuring: u32 = 0;

fn preferredWidthsOf(l: *Layout, id: BoxId, contents_only: bool) Error!Widths {
    // A box's preferred widths are its subtree's alone: measured once
    // per layout (nested flex containers measure their items again at
    // every level — GitHub's menus cost megabytes before this).
    const cache = if (contents_only) &l.content_widths else &l.preferred_widths;
    while (cache.len < l.boxes.len) try cache.append(l.a, .none);
    if (cache.get(id).get()) |w| return w;
    // The layout before measured the same subtree: its widths stand.
    if (id < l.match.len and l.match[id] != no_entry and l.same[id].widths) {
        const p = l.prev.?;
        const old = if (contents_only) &p.content_widths else &p.preferred_widths;
        if (l.match[id] < old.len) if (old.get(l.match[id]).get()) |w| {
            cache.at(id).* = .of(w);
            l.inc.widths_reused += 1;
            return w;
        };
    }
    const w = try measureWidths(l, id, contents_only);
    // (The list may have grown while measuring; an entry never moves.)
    if (id < cache.len) cache.at(id).* = .of(w);
    return w;
}

fn measureWidths(l: *Layout, id: BoxId, contents_only: bool) Error!Widths {
    measuring += 1;
    defer measuring -= 1;
    const b = l.box(id);
    const st = b.style;
    // The edges as measured (a percentage of nothing) for the
    // measurement alone: a box measured after it was laid out — an
    // ancestor shrinking to fit in the absolutes' pass — kept them, its
    // `padding: 20%` laid out as 0 (found by the incremental layout's
    // comparison, which skips the measurement, 2026-12-18).
    const saved = .{ b.padding, b.border };
    defer {
        const nb = l.box(id);
        nb.padding = saved[0];
        nb.border = saved[1];
    }
    for (0..4) |i| {
        b.padding[i] = resolveLP(st.padding[i], 0);
        b.border[i] = st.borderWidth(i);
    }
    const extras = horizontalExtras(b);
    if (isReplacedBox(l, b)) {
        const size = replacedSize(l, id, 0);
        // A replaced box limited by a percentage (`img { max-width: 100% }`,
        // the web's way of letting a picture shrink to its column) has no
        // minimum of its own: a 330px picture fits a 22em infobox, and
        // the table's columns are not forced past its width (2026-09-24).
        const shrinks = st.max_width == .percent or st.max_width == .calc or st.width == .percent;
        return .{ .min = if (shrinks) extras else size[0] + extras, .max = size[0] + extras };
    }
    if (isTableBox(b)) {
        const tw = try tableWidths(l, id);
        if (st.width == .px and !contents_only) {
            const w = @max(tw.min, if (st.box_sizing == .border_box) st.width.px else st.width.px + extras);
            return .{ .min = w, .max = w };
        }
        return tw;
    }
    if (st.width == .px and !contents_only) {
        const w = if (st.box_sizing == .border_box) st.width.px else st.width.px + extras;
        return clampWidths(b, .{ .min = w, .max = w });
    }
    var min: f64 = 0;
    var max: f64 = 0;
    if (isGridContainer(b)) {
        const gw = try gridWidths(l, id);
        min = gw.min;
        max = gw.max;
    } else if (isFlexContainer(b)) {
        // A row's max-content is its items' side by side (plus gaps),
        // its min-content the widest item's unless it cannot wrap; a
        // column's are the widest item's.
        const row = st.flex_direction == .row or st.flex_direction == .row_reverse;
        var n: usize = 0;
        for (b.children.items) |c| {
            const cb = l.get(c);
            if (cb.isPositioned()) continue;
            const cw = try preferredWidths(l, c);
            const cm = (resolveLA(cb.style.margin[1], 0) orelse 0) + (resolveLA(cb.style.margin[3], 0) orelse 0);
            if (row) {
                max += cw.max + cm;
                if (st.flex_wrap == .nowrap) min += cw.min + cm else min = @max(min, cw.min + cm);
            } else {
                max = @max(max, cw.max + cm);
                min = @max(min, cw.min + cm);
            }
            n += 1;
        }
        if (row and n > 1) {
            const gap = resolveLP(st.column_gap, 0) * @as(f64, @floatFromInt(n - 1));
            max += gap;
            if (st.flex_wrap == .nowrap) min += gap;
        }
    } else if (hasInlineContent(l, id)) {
        const mark = l.scratch_fba.end_index;
        defer l.scratch_fba.end_index = mark;
        const items = try collectItemsFor(l, id, l.fonts, true);
        var line: f64 = 0;
        var word: f64 = 0;
        for (items) |it| {
            switch (it.kind) {
                .text, .atomic, .inline_open, .inline_close, .marker => {
                    line += it.w;
                    word += it.min_w orelse it.w;
                    if (it.kind == .atomic or it.kind == .text) {
                        min = @max(min, word);
                        if (it.kind == .atomic or (it.kind == .text and !it.no_break and (it.break_after or endsWithBreakAfter(it.text)))) word = 0;
                    }
                },
                .space => {
                    min = @max(min, word);
                    word = 0;
                    line += it.w;
                },
                .br, .newline => {
                    min = @max(min, word);
                    word = 0;
                    max = @max(max, line);
                    line = 0;
                },
            }
        }
        min = @max(min, word);
        max = @max(max, line);
        if (st.white_space == .nowrap or st.white_space == .pre) min = max;
        // Its floats sit on its lines, beside the text.
        const fw = try floatWidths(l, id);
        min = @max(min, fw.min);
        max += fw.max;
    } else {
        // Floats side by side until a block or a `clear` comes between.
        var run: f64 = 0;
        for (b.children.items) |c| {
            const cb = l.get(c);
            if (cb.isPositioned()) continue;
            const cw = try preferredWidths(l, c);
            const cm = (resolveLA(cb.style.margin[1], 0) orelse 0) + (resolveLA(cb.style.margin[3], 0) orelse 0);
            min = @max(min, cw.min + cm);
            if (cb.isFloat()) {
                if (cb.style.clear != .none) run = 0;
                run += cw.max + cm;
                max = @max(max, run);
                continue;
            }
            run = 0;
            max = @max(max, cw.max + cm);
        }
    }
    if (isMulticol(l, b)) {
        const mw = multicolWidths(st, .{ .min = min, .max = max });
        min = mw.min;
        max = mw.max;
    }
    const w: Widths = .{ .min = min + extras, .max = max + extras };
    return if (contents_only) w else clampWidths(b, w);
}

/// The floats among inline content's children (inline boxes looked
/// through): the widest one's minimum, and the longest run of them side
/// by side (a `clear` starts a run again) — a shrink-to-fit box holding
/// floated items was as narrow as its text alone, 0 px with none, and
/// stacked them (Wikipedia's footer icons, 2026-12-15).
fn floatWidths(l: *Layout, id: BoxId) Error!Widths {
    var out: Widths = .{ .min = 0, .max = 0 };
    var run: f64 = 0;
    try floatWidthsIn(l, id, &out, &run);
    return out;
}

fn floatWidthsIn(l: *Layout, id: BoxId, out: *Widths, run: *f64) Error!void {
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.kind == .inline_box) {
            try floatWidthsIn(l, c, out, run);
            continue;
        }
        if (!cb.isFloat()) continue;
        const cw = try preferredWidths(l, c);
        const cm = (resolveLA(cb.style.margin[1], 0) orelse 0) + (resolveLA(cb.style.margin[3], 0) orelse 0);
        if (cb.style.clear != .none) run.* = 0;
        run.* += cw.max + cm;
        out.min = @max(out.min, cw.min + cm);
        out.max = @max(out.max, run.*);
    }
}

/// A box's contributions are its sizes under its own `min-width` and
/// `max-width` (CSS Sizing 3, §5.1): Google's Sign in button is
/// `min-width: 85px` over 72px of text, and the float holding it was
/// sized 13px short of it, so the button wrapped under the apps grid
/// (2026-12-15). Only lengths: a percentage of the width being found
/// is cyclic, and behaves as its initial value here.
fn clampWidths(b: *const Box, w: Widths) Widths {
    const st = b.style;
    // (Min and max widths on table cells are undefined in CSS 2.1 and
    // browsers leave them out of the column widths.)
    if (st.display == .table_cell) return w;
    const extras = horizontalExtras(b);
    var out = w;
    if (st.max_width == .px) {
        const hi = if (st.box_sizing == .border_box) @max(st.max_width.px, extras) else st.max_width.px + extras;
        out.min = @min(out.min, hi);
        out.max = @min(out.max, hi);
    }
    if (st.min_width == .px) {
        const lo = if (st.box_sizing == .border_box) st.min_width.px else st.min_width.px + extras;
        out.min = @max(out.min, lo);
        out.max = @max(out.max, lo);
    }
    return out;
}

// ------------------------------------------------------ inline layout

const ItemKind = enum { text, space, atomic, inline_open, inline_close, br, newline, marker };

const Item = struct {
    kind: ItemKind,
    box: BoxId,
    text: []const u8 = "",
    w: f64 = 0,
    /// Atomic and marker items: height and baseline offset from the top.
    h: f64 = 0,
    baseline: f64 = 0,
    /// A space that must not be a break opportunity (`nowrap`).
    no_break: bool = false,
    /// Measuring: an atomic's min-content width (`w` is its max).
    min_w: ?f64 = null,
    /// A line may break after this text item though no space follows: a
    /// cluster of a script written without spaces (Thai, Lao, Khmer,
    /// Myanmar; `textrun.breaksAnywhere`).
    break_after: bool = false,
    /// How far a fallback face's ascent and descent reach past the
    /// font's own (`Fonts.extent`): a line of `line-height: normal`
    /// grows by them, as browsers include every used face's metrics.
    grow_above: f64 = 0,
    grow_below: f64 = 0,
    /// Bidi (`bidiItems`): the item's embedding level, its paragraph's
    /// level (0 or 1), and — for a word cut at a level change — that it
    /// runs on into the next item with no break opportunity between.
    level: u8 = 0,
    base: u8 = 0,
    glued: bool = false,
};

/// Whether a break may occur between two ideographs (each is a word).
/// A break opportunity after a dash inside a word (UAX #14: after a
/// hyphen or en dash, class BA, and an em dash, B2; after a
/// hyphen-minus, HY, unless a digit follows, as in "-5"): the portal's
/// "Emigliàn–Rumagnòl" wrapped at its dash in Chrome and overflowed its
/// column here, putting the language list one column off (2026-12-15).
/// `next` is the code point after the dash; a dash that starts the word
/// is not a break (the caller checks). Tibetan, written without spaces
/// between words, breaks after each syllable's tsheg (U+0F0B) and the
/// other BA marks of its block (UAX #14), and after a shad (class EX);
/// never before a shad or after the non-breaking tsheg (GL, U+0F0C).
fn breaksAfter(cp: u21, next: u21) bool {
    return switch (cp) {
        0x2010, 0x2012, 0x2013, 0x2014 => true,
        '-' => !(next >= '0' and next <= '9') and next != '-',
        0x0F0B, 0x0F34, 0x0F7F, 0x0F85, 0x0FBE, 0x0FBF, 0x0FD2, 0x0F0D...0x0F11, 0x0F14 => !tibetanNoBreakBefore(next),
        else => false,
    };
}

/// How far a glyph of text in style `st` may stand outside its fragment
/// (and its line box): a font size, and two pixels of rounding and
/// emboldening. Nastaliq is the exception: its outlines reach 1.38 em
/// below the baseline and 1.81 above (its hhea says 0.60 and 1.90; the
/// cascade of a word runs past both), so text set in it (`lang` of
/// Urdu, Shahmukhi, Saraiki, Kashmiri) reaches a quarter more. Every
/// cull, band and damage test that asks where text ink can be asks here.
pub fn glyphReach(st: anytype) f64 {
    const k: f64 = if (st.lang.len != 0 and script.nastaliqLang(st.lang)) 1.25 else 1.0;
    return st.font_size * k + 2;
}

fn cpAt(text: []const u8, at: usize) u21 {
    const n = ui.typeface.utf8Len(text[at]);
    return std.unicode.utf8Decode(text[at..@min(at + n, text.len)]) catch 0xfffd;
}

/// Tibetan marks a line may not start with: the shads and their kin
/// (EX), the non-breaking tsheg and the gter tsheg (GL).
fn tibetanNoBreakBefore(cp: u21) bool {
    return switch (cp) {
        0x0F08, 0x0F0C, 0x0F0D...0x0F11, 0x0F12, 0x0F14, 0x0FD9, 0x0FDA => true,
        else => false,
    };
}

fn endsWithBreakAfter(text: []const u8) bool {
    if (text.len < 2) return false;
    var i: usize = text.len - 1;
    while (i > 0 and (text[i] & 0xc0) == 0x80) i -= 1;
    if (i == 0) return false;
    const cp = std.unicode.utf8Decode(text[i..]) catch return false;
    return breaksAfter(cp, 'a');
}

fn isCjk(cp: u21) bool {
    return (cp >= 0x2e80 and cp <= 0x9fff) or (cp >= 0xac00 and cp <= 0xd7af) or (cp >= 0xf900 and cp <= 0xfaff) or (cp >= 0xff00 and cp <= 0xffef) or (cp >= 0x3000 and cp <= 0x30ff) or (cp >= 0x20000 and cp <= 0x2ffff);
}

/// The inline items of a block container: text cut at its break
/// opportunities with white-space applied, inline boxes opened and
/// closed, atomic inlines sized.
fn collectItems(l: *Layout, id: BoxId, fonts: Fonts) Error![]const Item {
    return collectItemsFor(l, id, fonts, false);
}

/// `measure`: for intrinsic widths only — an atomic inline is not laid
/// out, its preferred widths stand for it (laying it out for every
/// measurement of every ancestor cost deep flex pages megabytes).
fn collectItemsFor(l: *Layout, id: BoxId, fonts: Fonts, measure: bool) Error![]const Item {
    var items: std.ArrayList(Item) = .empty;
    const b = l.get(id);
    // Bidi: decided before the items are made (one scan of the text), so
    // a word is measured once, in the direction it is drawn.
    const bidi_here = needsBidi(l, id);
    const saved = l.bidi_collect;
    l.bidi_collect = bidi_here;
    defer l.bidi_collect = saved;
    if (b.marker_text.len > 0 and b.style.list_style_position == .inside) {
        const font = fontOf(b.style);
        const m = fonts.metrics(font);
        try items.append(sa(l), .{ .kind = .marker, .box = id, .text = b.marker_text, .w = fonts.advance(font, b.marker_text), .h = m.ascent + m.descent, .baseline = m.ascent });
    }
    var prev_space = true; // a line starts as if after a space
    try collectInto(l, id, fonts, &items, &prev_space, measure);
    if (bidi_here) return bidiItems(l, id, fonts, items.items);
    return items.items;
}

fn collectInto(l: *Layout, id: BoxId, fonts: Fonts, items: *std.ArrayList(Item), prev_space: *bool, measure: bool) Error!void {
    const children = l.get(id).children.items;
    for (children) |c| {
        const cb = l.box(c);
        if (cb.isPositioned()) {
            try addAbsolute(l, c);
            // Its static position is the line's pen where it stood: an
            // item of no width marks it (not when measuring, where it
            // would count as a break between words).
            if (!measure) try items.append(sa(l), .{ .kind = .atomic, .box = c, .w = 0, .h = 0 });
            continue;
        }
        if (cb.isFloat()) {
            // Placed when the line is built: an atomic item of no width
            // stands in so the position is known.
            try items.append(sa(l), .{ .kind = .atomic, .box = c, .w = 0, .h = 0 });
            continue;
        }
        switch (cb.kind) {
            .text => try textItems(l, c, fonts, items, prev_space),
            .br => {
                try items.append(sa(l), .{ .kind = .br, .box = c });
                prev_space.* = true;
            },
            .inline_box => {
                const cb_w = containerWidth(l, c);
                _ = resolveEdges(cb, cb_w);
                cb.margin = .{ 0, resolveLA(cb.style.margin[1], cb_w) orelse 0, 0, resolveLA(cb.style.margin[3], cb_w) orelse 0 };
                // The open item carries the start edge, the close the end
                // edge: the right ones for a right-to-left box.
                const left_edge = cb.margin[3] + cb.border[3] + cb.padding[3];
                const right_edge = cb.margin[1] + cb.border[1] + cb.padding[1];
                const rtl_box = cb.style.direction == .rtl;
                try items.append(sa(l), .{ .kind = .inline_open, .box = c, .w = if (rtl_box) right_edge else left_edge });
                try collectInto(l, c, fonts, items, prev_space, measure);
                try items.append(sa(l), .{ .kind = .inline_close, .box = c, .w = if (rtl_box) left_edge else right_edge });
            },
            .inline_block, .block, .anon_block => {
                if (measure) {
                    const pw = try preferredWidths(l, c);
                    const m = (resolveLA(cb.style.margin[1], 0) orelse 0) + (resolveLA(cb.style.margin[3], 0) orelse 0);
                    try items.append(sa(l), .{ .kind = .atomic, .box = c, .w = pw.max + m, .min_w = pw.min + m });
                    prev_space.* = false;
                    continue;
                }
                const size = try layoutAtomic(l, c);
                try items.append(sa(l), .{ .kind = .atomic, .box = c, .w = size.w, .h = size.h, .baseline = size.baseline });
                prev_space.* = false;
            },
            else => {},
        }
    }
}

// ------------------------------------------------------------------ bidi
//
// CSS Writing Modes 3 §2.4: a block container's inline content is one or
// more bidi paragraphs (a forced break ends one). Its text is built in
// order, an atomic inline as U+FFFC, the controls `unicode-bidi` and
// `direction` stand for inserted where inline boxes open and close;
// `lib/bidi.zig` resolves a level per byte, once; each word is cut where
// the level changes and measured in its direction. Lines are broken in
// logical order as ever; then each line is reordered (L1, L2) by
// `placeBidiLine`. A paragraph with no right-to-left text in a
// left-to-right block takes none of this (`needsBidi`: one scan).

/// Whether this block's inline content needs the bidi algorithm: the
/// block reads right to left, an inline box embeds or isolates right to
/// left, or the text holds a right-to-left character or an explicit
/// control (`bidi.needsResolution`).
fn needsBidi(l: *const Layout, id: BoxId) bool {
    if (l.get(id).style.direction == .rtl) return true;
    return subtreeNeedsBidi(l, id);
}

fn subtreeNeedsBidi(l: *const Layout, id: BoxId) bool {
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        switch (cb.kind) {
            .text => if (bidi.needsResolution(cb.text)) return true,
            .inline_box => {
                if (cb.style.direction == .rtl and cb.style.unicode_bidi != .normal) return true;
                if (subtreeNeedsBidi(l, c)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// The controls an inline box's `unicode-bidi` and `direction` insert
/// where it opens (§2.4.2's table) and where it closes.
fn bidiOpen(st: *const Computed) []const u8 {
    const rtl = st.direction == .rtl;
    return switch (st.unicode_bidi) {
        .normal => "",
        .embed => if (rtl) "\u{202b}" else "\u{202a}",
        .isolate => if (rtl) "\u{2067}" else "\u{2066}",
        .bidi_override => if (rtl) "\u{202e}" else "\u{202d}",
        .isolate_override => if (rtl) "\u{2067}\u{202e}" else "\u{2066}\u{202d}",
        .plaintext => "\u{2068}",
    };
}

fn bidiClose(st: *const Computed) []const u8 {
    return switch (st.unicode_bidi) {
        .normal => "",
        .embed, .bidi_override => "\u{202c}",
        .isolate, .plaintext => "\u{2069}",
        .isolate_override => "\u{202c}\u{2069}",
    };
}

/// A paragraph's opening: the block's own override (`bidi-override` on
/// a block container reaches its inline content), and the controls of
/// the inline boxes still open across a forced break.
fn bidiParagraphStart(l: *Layout, text: *std.ArrayList(u8), block: *const Computed, open: []const BoxId) Error!void {
    if (block.unicode_bidi == .bidi_override or block.unicode_bidi == .isolate_override)
        try text.appendSlice(sa(l), if (block.direction == .rtl) "\u{202e}" else "\u{202d}");
    for (open) |b| try text.appendSlice(sa(l), bidiOpen(l.get(b).style));
}

/// Levels for the items of block `id` (in logical order, as collected):
/// the paragraph text built and resolved, each text item cut at its
/// level changes and measured in its direction (a word of a script
/// written without spaces then cut into its clusters, as `wordItems`
/// does), the rest given the level of where they stand.
fn bidiItems(l: *Layout, id: BoxId, fonts: Fonts, raw: []const Item) Error![]const Item {
    const block = l.get(id).style;
    const a = sa(l);
    var text: std.ArrayList(u8) = .empty;
    const pos = try a.alloc(u32, raw.len);
    var open: std.ArrayList(BoxId) = .empty;
    try bidiParagraphStart(l, &text, block, open.items);
    for (raw, 0..) |it, k| {
        pos[k] = @intCast(text.items.len);
        switch (it.kind) {
            .text, .space => try text.appendSlice(a, it.text),
            .atomic => if (!l.get(it.box).isOutOfFlow()) try text.appendSlice(a, "\u{fffc}"),
            .marker => try text.appendSlice(a, "\u{fffc}"),
            .inline_open => {
                try text.appendSlice(a, bidiOpen(l.get(it.box).style));
                try open.append(a, it.box);
            },
            .inline_close => {
                try text.appendSlice(a, bidiClose(l.get(it.box).style));
                if (open.items.len > 0) open.items.len -= 1;
            },
            .br, .newline => {
                try text.append(a, '\n');
                try bidiParagraphStart(l, &text, block, open.items);
            },
        }
    }
    const all = text.items;
    const levels = try a.alloc(bidi.Level, all.len);
    // Each paragraph's level, by where it ends.
    var bases: std.ArrayList(struct { end: usize, base: u8 }) = .empty;
    var s: usize = 0;
    while (s < all.len) {
        const e = bidi.paragraphEnd(all, s);
        const dir: bidi.Direction = if (block.unicode_bidi == .plaintext) .auto else if (block.direction == .rtl) .rtl else .ltr;
        const para = try bidi.resolve(a, all[s..e], dir, levels[s..e]);
        try bases.append(a, .{ .end = e, .base = para.base });
        s = e;
    }
    const block_base: u8 = if (block.direction == .rtl) 1 else 0;
    var out: std.ArrayList(Item) = .empty;
    try out.ensureTotalCapacity(a, raw.len);
    var pi: usize = 0;
    for (raw, 0..) |it_in, k| {
        var it = it_in;
        const p = pos[k];
        while (pi < bases.items.len and p >= bases.items[pi].end) pi += 1;
        it.base = if (pi < bases.items.len) bases.items[pi].base else if (bases.items.len > 0) bases.items[bases.items.len - 1].base else block_base;
        const at_p: u8 = if (p < all.len) levels[p] else it.base;
        const before_p: u8 = if (p > 0) levels[p - 1] else it.base;
        switch (it.kind) {
            .text => {
                const lv = levels[p..][0..it.text.len];
                const st = l.get(it.box).style;
                var font = fontOf(st);
                const m = fonts.metrics(font);
                var a0: usize = 0;
                while (a0 < lv.len) {
                    var a1 = a0 + 1;
                    while (a1 < lv.len and lv[a1] == lv[a0]) a1 += 1;
                    var piece = it;
                    piece.text = it.text[a0..a1];
                    piece.level = lv[a0];
                    piece.glued = a1 < lv.len;
                    font.rtl = lv[a0] & 1 == 1;
                    if (!font.rtl and !it.no_break and textrun.hasBreakAnywhere(piece.text)) {
                        const first = out.items.len;
                        try wordItems(l, it.box, fonts, font, m, piece.text, it.no_break, &out);
                        for (out.items[first..]) |*q| {
                            q.level = piece.level;
                            q.base = piece.base;
                        }
                        if (out.items.len > first) out.items[out.items.len - 1].glued = piece.glued;
                    } else {
                        piece.w = fonts.advance(font, piece.text);
                        try out.append(a, piece);
                    }
                    a0 = a1;
                }
                continue;
            },
            .space, .marker => it.level = at_p,
            .atomic => it.level = if (l.get(it.box).isOutOfFlow()) before_p else at_p,
            .inline_open, .inline_close => it.level = at_p,
            .br, .newline => it.level = it.base,
        }
        try out.append(a, it);
    }
    return out.items;
}

/// `text` as a reader sees it, left to right, for a paragraph of base
/// direction `rtl`: each right-to-left run reversed by code point and
/// its brackets mirrored. For short labels drawn as one left-to-right
/// string (a list marker: "1. " in a right-to-left list reads " .1").
fn visualText(l: *Layout, text: []const u8, rtl: bool) Error![]const u8 {
    if (!rtl and !bidi.needsResolution(text)) return text;
    const a = sa(l);
    const levels = try a.alloc(bidi.Level, text.len);
    const para = try bidi.resolve(a, text, if (rtl) .rtl else .ltr, levels);
    const lv = try a.alloc(bidi.Level, text.len);
    const runs = try a.alloc(bidi.Run, @max(1, text.len));
    const line = para.line(0, text.len, lv, runs);
    var out = try l.a.alloc(u8, text.len);
    var n: usize = 0;
    for (line.runs) |r| {
        if (!r.rtl()) {
            @memcpy(out[n..][0 .. r.end - r.start], text[r.start..r.end]);
            n += r.end - r.start;
            continue;
        }
        var i = r.end;
        while (i > r.start) {
            var k = i - 1;
            while (k > r.start and text[k] & 0xc0 == 0x80) k -= 1;
            const cp = std.unicode.utf8Decode(text[k..i]) catch 0xfffd;
            const m = bidi.displayCodepoint(cp, r.level);
            const len = std.unicode.utf8CodepointSequenceLength(m) catch 1;
            if (len == i - k) {
                _ = std.unicode.utf8Encode(m, out[n..][0..len]) catch {};
            } else @memcpy(out[n..][0 .. i - k], text[k..i]);
            n += i - k;
            i = k;
        }
    }
    return out[0..n];
}

fn containerWidth(l: *const Layout, id: BoxId) f64 {
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.isBlockLevel() or pb.kind == .inline_block) return pb.contentW();
    }
    return l.viewport_w;
}

/// Text into words and spaces under its white-space mode.
fn textItems(l: *Layout, id: BoxId, fonts: Fonts, items: *std.ArrayList(Item), prev_space: *bool) Error!void {
    const b = l.get(id);
    const st = b.style;
    const font = fontOf(st);
    const m = fonts.metrics(font);
    const text = try transformCase(l, b.text, st.text_transform);
    const preserve = st.white_space == .pre or st.white_space == .pre_wrap or st.white_space == .break_spaces;
    const keep_newlines = preserve or st.white_space == .pre_line;
    const no_break = st.white_space == .nowrap or st.white_space == .pre;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\n' and keep_newlines) {
            try items.append(sa(l), .{ .kind = .newline, .box = id });
            prev_space.* = true;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c) {
            if (preserve) {
                // Every space is kept; a tab is eight of them.
                const s: []const u8 = if (c == '\t') "        " else " ";
                try items.append(sa(l), .{ .kind = .space, .box = id, .text = s, .w = fonts.advance(font, s), .h = m.ascent + m.descent, .baseline = m.ascent, .no_break = no_break });
                i += 1;
                continue;
            }
            var j = i;
            while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\n' or text[j] == '\r' or text[j] == 0x0c)) j += 1;
            if (!prev_space.*) try items.append(sa(l), .{ .kind = .space, .box = id, .text = " ", .w = fonts.advance(font, " "), .h = m.ascent + m.descent, .baseline = m.ascent, .no_break = no_break });
            prev_space.* = true;
            i = j;
            continue;
        }
        // A word: up to the next space; each ideograph its own word.
        var j = i;
        while (j < text.len) {
            const cl = ui.typeface.utf8Len(text[j]);
            const cp = std.unicode.utf8Decode(text[j..@min(j + cl, text.len)]) catch 0;
            if (text[j] == ' ' or text[j] == '\t' or text[j] == '\n' or text[j] == '\r' or text[j] == 0x0c) break;
            if (j > i and isCjk(cp)) break;
            j += cl;
            if (isCjk(cp)) break;
            if (j > i + cl and j < text.len and breaksAfter(cp, cpAt(text, j))) break;
        }
        const word = text[i..j];
        if (l.bidi_collect) {
            // Measured once its level is known (`bidiItems`).
            const ext = fonts.extent(font, word);
            try items.append(sa(l), .{ .kind = .text, .box = id, .text = word, .h = m.ascent + m.descent, .baseline = m.ascent, .no_break = no_break, .grow_above = @max(0, ext.ascent - m.ascent), .grow_below = @max(0, ext.descent - m.descent) });
        } else try wordItems(l, id, fonts, font, m, word, no_break, items);
        prev_space.* = false;
        i = j;
    }
}

/// The items of one word (text between spaces): one item, or — for a
/// word with text of a script written without spaces (Thai, Lao, Khmer,
/// Myanmar) — one item per cluster, each a break opportunity after it
/// (UAX #14's class SA without a dictionary: a line breaks between
/// clusters rather than overflowing; never inside one). Each item is
/// measured alone, as paint draws it.
fn wordItems(l: *Layout, id: BoxId, fonts: Fonts, font: Font, m: FontMetrics, word: []const u8, no_break: bool, items: *std.ArrayList(Item)) Error!void {
    const ext = fonts.extent(font, word);
    const base: Item = .{ .kind = .text, .box = id, .text = word, .h = m.ascent + m.descent, .baseline = m.ascent, .no_break = no_break, .grow_above = @max(0, ext.ascent - m.ascent), .grow_below = @max(0, ext.descent - m.descent) };
    if (no_break or !textrun.hasBreakAnywhere(word)) {
        var it = base;
        it.w = fonts.advance(font, word);
        return items.append(sa(l), it);
    }
    var buf: [257]textrun.Stop = undefined;
    var start: usize = 0;
    while (start < word.len) {
        // A word longer than the stop buffer is taken a piece at a time,
        // each cut at a cluster (`safeCut`).
        const end = textrun.safeCut(word, start, buf.len - 1);
        const piece = word[start..end];
        const st = fonts.stops(font, piece, &buf);
        var k: usize = 0;
        while (k + 1 < st.list.len) : (k += 1) {
            const a = st.list[k].at;
            const b = st.list[k + 1].at;
            var it = base;
            it.text = piece[a..b];
            it.w = fonts.advance(font, it.text);
            // Between two clusters of such a script (Latin letters in the
            // same word stay together, and so does the word's end).
            it.break_after = k + 2 < st.list.len and textrun.hasBreakAnywhere(it.text) and textrun.hasBreakAnywhere(piece[b..st.list[k + 2].at]);
            try items.append(sa(l), it);
        }
        start = end;
    }
}

fn transformCase(l: *Layout, text: []const u8, t: style.TextTransform) Error![]const u8 {
    switch (t) {
        .none => return text,
        .uppercase => {
            const out = try l.a.dupe(u8, text);
            for (out) |*c| c.* = std.ascii.toUpper(c.*);
            return out;
        },
        .lowercase => {
            const out = try l.a.dupe(u8, text);
            for (out) |*c| c.* = std.ascii.toLower(c.*);
            return out;
        },
        .capitalize => {
            const out = try l.a.dupe(u8, text);
            var at_start = true;
            for (out) |*c| {
                if (c.* == ' ' or c.* == '\n' or c.* == '\t') {
                    at_start = true;
                } else if (at_start) {
                    c.* = std.ascii.toUpper(c.*);
                    at_start = false;
                }
            }
            return out;
        },
    }
}

const AtomicSize = struct { w: f64, h: f64, baseline: f64 };

/// An inline-block or replaced element laid out on its own: its
/// margin box size and its baseline.
fn layoutAtomic(l: *Layout, id: BoxId) Error!AtomicSize {
    // Measured before (a container's preferred widths lay its atomics
    // out): what that left behind goes first.
    if (l.get(id).laid_out) try purgeSubtree(l, id);
    const b = l.box(id);
    const cb_w = containerWidth(l, id);
    const margins = resolveEdges(b, cb_w);
    b.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
    const extras = horizontalExtras(b);
    if (b.node != null and isReplaced(l, b.node.?)) {
        const size = replacedSize(l, id, cb_w);
        b.x = 0;
        b.y = 0;
        b.w = size[0] + extras;
        b.h = size[1] + verticalExtras(b);
        b.laid_out = true;
        // A replaced element sits on its bottom margin edge.
        return .{ .w = b.w + b.margin[1] + b.margin[3], .h = b.h + b.margin[0] + b.margin[2], .baseline = b.h + b.margin[0] };
    }
    // Measuring, a percentage width is `auto` (CSS Sizing's cyclic
    // percentages).
    const pct_width = b.style.width == .percent or b.style.width == .calc;
    const width = if (if (measuring > 0 and pct_width) null else resolveLA(b.style.width, cb_w)) |w| (if (b.style.box_sizing == .border_box) w - extras else w) else if (try intrinsicWidth(l, id, cb_w - b.margin[1] - b.margin[3] - extras)) |w| w else blk: {
        // Shrink-to-fit: the preferred widths are border-box ones.
        const pref = try preferredWidths(l, id);
        const avail = cb_w - b.margin[1] - b.margin[3] - extras;
        break :blk @min(@max(pref.min - extras, avail), pref.max - extras);
    };
    b.w = constrainWidth(b, width, cb_w) + extras;
    b.x = 0;
    b.y = 0;
    var inner: Bfc = .{ .root = id };
    try layoutBlockContents(l, id, &inner, cb_w);
    // The baseline is the last line's, or the bottom margin edge when
    // it has no lines or hides its overflow.
    var baseline = b.h + b.margin[0];
    if (b.style.overflow_y == .visible) if (lastBaseline(l, id)) |lb| {
        baseline = lb - b.y + b.margin[0];
    };
    return .{ .w = b.w + b.margin[1] + b.margin[3], .h = b.h + b.margin[0] + b.margin[2], .baseline = baseline };
}

/// The first line box in a block's in-flow subtree.
fn firstLine(l: *const Layout, id: BoxId) ?Line {
    const b = l.get(id);
    if (b.lines.items.len > 0) return b.lines.items[0];
    for (b.children.items) |c| {
        const cb = l.get(c);
        if (cb.isOutOfFlow() or !cb.isBlockLevel()) continue;
        if (firstLine(l, c)) |ln| return ln;
    }
    return null;
}

fn lastBaseline(l: *const Layout, id: BoxId) ?f64 {
    const b = l.get(id);
    if (b.lines.items.len > 0) return b.lines.items[b.lines.items.len - 1].baseline;
    var i = b.children.items.len;
    while (i > 0) {
        i -= 1;
        const c = b.children.items[i];
        if (l.get(c).isOutOfFlow()) continue;
        if (lastBaseline(l, c)) |lb| return lb;
    }
    return null;
}

/// A replaced element's content size. A picture: the `width` and
/// `height` it is given (HTML's attributes arrive as presentational
/// hints), one of them completing the other by the picture's ratio (or
/// the attributes' when it has not arrived), else its natural size —
/// then min/max width, the ratio kept. Without a picture or a size, an
/// image takes no room; video, canvas and frames are 300×150. A control
/// sizes by its type (a text field 12em wide, a button around its text).
fn replacedSize(l: *const Layout, id: BoxId, cb_w: f64) [2]f64 {
    const b = l.get(id);
    const node = b.node.?;
    const doc = l.doc;
    const st = b.style;
    const border_box = st.box_sizing == .border_box;
    var w: ?f64 = resolveLA(st.width, cb_w);
    if (w != null and border_box) w = @max(0, w.? - horizontalExtras(b));
    // A percentage height is of the containing block's, when that is
    // definite (CSS 2.1 §10.5); else it behaves as auto. A picture in a
    // 540 px slide at `height: 100%` took its natural ratio's 933.
    // An absolutely positioned one's is its containing block's padding
    // box, laid out by the time it is (`layoutAbsolute` runs last).
    const pct_base: ?f64 = if (b.isPositioned()) blk: {
        const cbb = l.get(containingBlockFor(l, id));
        break :blk if (cbb.kind == .root) l.viewport_h else @max(0, cbb.h - cbb.border[0] - cbb.border[2]);
    } else if (b.parent) |p| definiteContentH(l, p) else null;
    var h: ?f64 = switch (st.height) {
        .px => |x| x,
        .percent, .calc => if (pct_base) |ph| resolveLA(st.height, ph) else null,
        .auto => null,
    };
    if (h != null and border_box) h = @max(0, h.? - verticalExtras(b));
    const em = st.font_size;
    const name = doc.get(node).name;
    if (std.mem.eql(u8, name, "img") or std.mem.eql(u8, name, "video") or std.mem.eql(u8, name, "canvas") or std.mem.eql(u8, name, "iframe") or std.mem.eql(u8, name, "svg") or std.mem.eql(u8, name, "embed") or std.mem.eql(u8, name, "object")) {
        var natural: ?[2]f64 = null;
        if (l.images) |imgs| if (imgs.get(node)) |bm| {
            // A picture's size is in CSS pixels (its pixels over its
            // density): zoomed like the rest.
            if (bm.size) |sz| {
                natural = .{ sz[0] * style.px_scale, sz[1] * style.px_scale };
            } else if (bm.w > 0 and bm.h > 0) natural = .{ @as(f64, @floatFromInt(bm.w)) / bm.density * style.px_scale, @as(f64, @floatFromInt(bm.h)) / bm.density * style.px_scale };
        };
        // An inline `<svg>` is sized by its `width` and `height`
        // attributes (CSS pixels) or its viewBox's ratio.
        if (natural == null and std.mem.eql(u8, name, "svg")) {
            const aw = attrNumber(doc, node, "width");
            const ah = attrNumber(doc, node, "height");
            var vr: ?f64 = null;
            if (doc.getAttr(node, "viewBox")) |vb| {
                var it = std.mem.tokenizeAny(u8, vb, " ,\t\r\n");
                _ = it.next();
                _ = it.next();
                const vw = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
                const vh = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
                if (vw > 0 and vh > 0) vr = vw / vh;
            }
            if (w == null and h == null and aw != null and ah != null) {
                w = aw.? * style.px_scale;
                h = ah.? * style.px_scale;
            } else if (w == null and h == null and aw != null) {
                w = aw.? * style.px_scale;
                if (vr) |r| h = w.? / r;
            } else if (w == null and h == null and ah != null) {
                h = ah.? * style.px_scale;
                if (vr) |r| w = h.? * r;
            }
            // A ratio and no size: the containing block's width (CSS
            // 2.1 §10.3.2's suggestion, and what browsers do).
            if (w == null and h == null and aw == null and ah == null) if (vr) |r| {
                w = cb_w;
                h = cb_w / r;
            };
            if (w != null and h == null) if (vr) |r| {
                h = w.? / r;
            };
            if (h != null and w == null) if (vr) |r| {
                w = h.? * r;
            };
        }
        // The ratio: the picture's, else the size attributes'.
        var ratio: ?f64 = if (natural) |nat| nat[0] / nat[1] else null;
        if (ratio == null) {
            const aw = attrNumber(doc, node, "width");
            const ah = attrNumber(doc, node, "height");
            if (aw != null and ah != null and ah.? > 0) ratio = aw.? / ah.?;
        }
        const is_img = std.mem.eql(u8, name, "img");
        const default: [2]f64 = if (natural) |nat| nat else if (is_img) .{ 0, 0 } else .{ 300 * style.px_scale, 150 * style.px_scale };
        var out: [2]f64 = undefined;
        if (w != null and h != null) {
            out = .{ w.?, h.? };
        } else if (w) |ww| {
            out = .{ ww, if (ratio) |r| ww / r else default[1] };
        } else if (h) |hh| {
            out = .{ if (ratio) |r| hh * r else default[0], hh };
        } else out = default;
        // min/max width, the height following when it was not given.
        const cw = constrainWidth(b, out[0], cb_w);
        if (cw != out[0]) {
            if (h == null) if (ratio) |r| {
                out[1] = cw / r;
            };
            out[0] = cw;
        }
        const max_h: ?f64 = switch (st.max_height) {
            .px => |mh| mh,
            .percent => |pc| if (pct_base) |ph| ph * pc / 100 else null,
            .calc => |m| if (pct_base) |ph| m.of(ph) else if (m.pct == 0) m.px else null,
            .none => null,
        };
        if (max_h) |mh| if (out[1] > mh) {
            if (w == null) if (ratio) |r| {
                out[0] = mh * r;
            };
            out[1] = mh;
        };
        return out;
    }
    // A control's line: its `line-height` when one is given (a site's
    // 24 px search field), else the 1.25 em it has always had.
    const line_h: f64 = if (st.line_height == .normal) em * 1.25 else st.lineHeightPx();
    if (std.mem.eql(u8, name, "textarea")) {
        // `rows` lines (2) of `cols` characters (20), HTML §4.10.11.
        const rows = attrNumber(doc, node, "rows") orelse 2;
        const cols = attrNumber(doc, node, "cols") orelse 20;
        const ch = l.fonts.advance(fontOf(st), "0");
        const tl: f64 = if (st.line_height == .normal) em * 1.2 else st.lineHeightPx();
        return .{ w orelse (if (ch > 0) ch else em * 0.5) * @max(1, cols), h orelse tl * @max(1, rows) };
    }
    if (std.mem.eql(u8, name, "select")) return .{ w orelse em * 8, h orelse line_h };
    // input: by type.
    const t = doc.getAttr(node, "type") orelse "text";
    if (std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio")) return .{ w orelse 13 * style.px_scale, h orelse 13 * style.px_scale };
    if (std.ascii.eqlIgnoreCase(t, "submit") or std.ascii.eqlIgnoreCase(t, "button") or std.ascii.eqlIgnoreCase(t, "reset")) {
        const font = fontOf(st);
        const label = doc.getAttr(node, "value") orelse "Submit";
        return .{ w orelse l.fonts.advance(font, label), h orelse line_h };
    }
    if (std.ascii.eqlIgnoreCase(t, "hidden")) return .{ 0, 0 };
    // A text field: `size` characters wide (20 by default).
    const chars = attrNumber(doc, node, "size") orelse 20;
    return .{ w orelse em * 0.5 * @max(1, chars), h orelse line_h };
}

/// A `transform`'s translation, applied as layout's last word on a box
/// (percentages of its own border box).
fn translateBox(l: *Layout, id: BoxId) Error!void {
    const b = l.get(id);
    const t = b.style.translate;
    const u = b.style.translate_prop;
    const none = struct {
        fn f(v: [2]style.LengthPercent) bool {
            return v[0] == .px and v[0].px == 0 and v[1] == .px and v[1].px == 0;
        }
    }.f;
    if (none(t) and none(u)) return;
    const dx = resolveLP(t[0], b.w) + resolveLP(u[0], b.w);
    const dy = resolveLP(t[1], b.h) + resolveLP(u[1], b.h);
    try moveBox(l, id, dx, dy);
    l.box(id).rel_dx += dx;
    l.box(id).rel_dy += dy;
}

/// A replaced box's content height once its content width is settled
/// (by a flex line, a stretch, or `left` and `right`): its own height,
/// else the width over its ratio.
fn replacedSizeAtWidth(l: *const Layout, id: BoxId, cb_w: f64, content_w: f64) f64 {
    const size = replacedSize(l, id, cb_w);
    const st = l.get(id).style;
    if (st.height != .auto or size[0] <= 0 or size[1] <= 0) return size[1];
    // Only a picture has a ratio: a form control stretched along a flex
    // line keeps its height (a `flex: 1` search field was as tall as its
    // width over 8).
    if (!hasNaturalRatio(l, id)) return size[1];
    return content_w * size[1] / size[0];
}

fn hasNaturalRatio(l: *const Layout, id: BoxId) bool {
    const node = l.get(id).node orelse return false;
    const name = l.doc.get(node).name;
    for ([_][]const u8{ "img", "video", "canvas", "svg", "embed", "object" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// What a replaced element's size reads besides its style
/// (`replacedSize`): its size attributes, an SVG's viewBox, a control's
/// type, label and size, and the picture the host has for it.
fn replacedKey(l: *const Layout, node: NodeId) u64 {
    var h = std.hash.Wyhash.init(2);
    for ([_][]const u8{ "width", "height", "viewBox", "type", "value", "size", "rows", "cols" }) |name| {
        if (l.doc.getAttr(node, name)) |v| {
            h.update(name);
            h.update(v);
        }
        h.update("\x00");
    }
    if (l.images) |imgs| if (imgs.get(node)) |bm| {
        h.update(std.mem.asBytes(&[2]u32{ bm.w, bm.h }));
        h.update(std.mem.asBytes(&bm.density));
        if (bm.size) |sz| h.update(std.mem.asBytes(&sz));
    };
    return h.final();
}

fn attrNumber(doc: *const Document, node: NodeId, name: []const u8) ?f64 {
    const v = std.mem.trim(u8, doc.getAttr(node, name) orelse return null, " \t\r\n");
    var end: usize = 0;
    while (end < v.len and (std.ascii.isDigit(v[end]) or v[end] == '.')) : (end += 1) {}
    if (end == 0 or (end < v.len and v[end] == '%')) return null;
    return std.fmt.parseFloat(f64, v[0..end]) catch null;
}

fn isReplacedBox(l: *const Layout, b: *const Box) bool {
    return b.node != null and b.kind != .text and isReplaced(l, b.node.?);
}

/// A fragment being assembled on the current line.
const Pending = struct {
    item: Item,
    x: f64,
    /// The index of the item after this one (to resume from a break).
    item_index_after: usize,
};

/// Lay out the inline content of block container `id` into line
/// boxes; returns the content height.
const scratch_size: usize = 2 << 20;

/// The scratch stack, falling back to the arena when it is full.
fn sa(l: *Layout) std.mem.Allocator {
    return .{ .ptr = l, .vtable = &scratch_vtable };
}
const scratch_vtable: std.mem.Allocator.VTable = .{ .alloc = scratchAlloc, .resize = scratchResize, .remap = scratchRemap, .free = scratchFree };
fn scratchOwns(l: *Layout, mem: []u8) bool {
    const p = @intFromPtr(mem.ptr);
    return p >= @intFromPtr(l.scratch_buf.ptr) and p < @intFromPtr(l.scratch_buf.ptr) + l.scratch_buf.len;
}
pub var stat_scratch_fallbacks: usize = 0;
pub var stat_scratch_peak: usize = 0;
fn scratchAlloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const l: *Layout = @ptrCast(@alignCast(ctx));
    if (l.scratch_fba.allocator().rawAlloc(n, alignment, ra)) |p| {
        stat_scratch_peak = @max(stat_scratch_peak, l.scratch_fba.end_index);
        return p;
    }
    stat_scratch_fallbacks += 1;
    return l.a.rawAlloc(n, alignment, ra);
}
fn scratchResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    const l: *Layout = @ptrCast(@alignCast(ctx));
    return if (scratchOwns(l, mem)) l.scratch_fba.allocator().rawResize(mem, alignment, new_len, ra) else l.a.rawResize(mem, alignment, new_len, ra);
}
fn scratchRemap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const l: *Layout = @ptrCast(@alignCast(ctx));
    return if (scratchOwns(l, mem)) l.scratch_fba.allocator().rawRemap(mem, alignment, new_len, ra) else l.a.rawRemap(mem, alignment, new_len, ra);
}
fn scratchFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
    const l: *Layout = @ptrCast(@alignCast(ctx));
    if (scratchOwns(l, mem)) l.scratch_fba.allocator().rawFree(mem, alignment, ra) else l.a.rawFree(mem, alignment, ra);
}

/// Counts for a tool's census: inline layouts run, lines made, and
/// lines made into a list that had no room (a fresh list, or growth).
pub var stat_inline_layouts: usize = 0;
pub var stat_lines: usize = 0;
pub var stat_line_growth: usize = 0;

noinline fn layoutInlineContent(l: *Layout, id: BoxId, bfc: *Bfc) Error!f64 {
    stat_inline_layouts += 1;
    const b = l.box(id);
    const st = b.style;
    const cx = b.contentX();
    const cw = b.contentW();
    var y = b.contentY();
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    const items = try collectItems(l, id, l.fonts);
    // Bidi: some item is not at level 0 (`bidiItems` ran and found right
    // to left text, or the block reads right to left). Otherwise every
    // line is placed as it always was.
    var bidi_on = false;
    for (items) |it| if (it.level != 0 or it.base != 0) {
        bidi_on = true;
        break;
    };
    const strut_font = fontOf(st);
    const strut_m = l.fonts.metrics(strut_font);
    const strut_lh = st.lineHeightPx();
    var pending: std.ArrayList(Pending) = .empty;
    var i: usize = 0;
    var first_line = true;
    var open_stack: std.ArrayList(BoxId) = .empty; // inline boxes open at line start
    var line_open: std.ArrayList(BoxId) = .empty;
    while (i < items.len or pending.items.len > 0) {
        // The line's horizontal extent between floats.
        const bounds = floatBounds(l, bfc, y, y + strut_lh, cx, cx + cw);
        const indent: f64 = if (first_line) resolveLP(st.text_indent, cw) else 0;
        // The paragraph's direction: the indent is on its start side.
        const para_rtl = if (i < items.len) items[i].base & 1 == 1 else st.direction == .rtl;
        const line_x = if (para_rtl) bounds.left else bounds.left + indent;
        var avail = bounds.right - line_x - (if (para_rtl) indent else 0);
        // Marker outside: painted left of the first line.
        var x: f64 = line_x;
        pending.clearRetainingCapacity();
        line_open.clearRetainingCapacity();
        try line_open.appendSlice(sa(l), open_stack.items);
        var last_break: ?usize = null; // index in pending after which we may break
        var forced = false;
        var consumed = i;
        var float_here: std.ArrayList(BoxId) = .empty;
        while (consumed < items.len) {
            const it = items[consumed];
            if (it.kind == .br or it.kind == .newline) {
                consumed += 1;
                forced = true;
                break;
            }
            if (it.kind == .atomic and l.get(it.box).isFloat()) {
                // A float already placed (this line was re-run) stays.
                if (!l.get(it.box).laid_out) try float_here.append(sa(l), it.box);
                consumed += 1;
                continue;
            }
            if (it.kind == .atomic and l.get(it.box).isPositioned()) {
                const pen = if (pending.items.len > 0) pending.items[pending.items.len - 1].x + pending.items[pending.items.len - 1].item.w else x;
                try addAbsoluteAt(l, it.box, .{ .anchor = id, .dx = pen - cx, .dy = y - b.contentY() });
                consumed += 1;
                continue;
            }
            // A collapsible space at the line start is dropped.
            if (it.kind == .space and !it.no_break and pending.items.len == 0 and it.text.len == 1 and l.get(it.box).style.white_space != .pre_wrap and l.get(it.box).style.white_space != .break_spaces) {
                consumed += 1;
                continue;
            }
            if (it.kind == .space and pending.items.len == 0 and st.white_space == .normal) {
                consumed += 1;
                continue;
            }
            // Before an atomic inline (or an ideograph) is a soft wrap
            // opportunity when the white-space around it wraps; inline
            // boxes opening just before it go to the next line with it.
            if (pending.items.len > 0 and wrapsBefore(l, it)) {
                var k = pending.items.len;
                while (k > 0 and pending.items[k - 1].item.kind == .inline_open) k -= 1;
                if (k > 0) last_break = k - 1;
            }
            const fits = x - line_x + it.w <= avail + 0.001;
            if (!fits and pending.items.len > 0 and last_break != null and (it.kind == .text or it.kind == .atomic or (it.kind == .space and it.no_break))) {
                // Break at the last opportunity. With none on the line
                // the content overflows: `nowrap` text, a word split by
                // markup and the atomics of a `nowrap` box stay on one
                // line (they wrapped before each item until 2026-12-15).
                if (last_break) |lb| {
                    // Inline boxes closing right after the break close on
                    // this line (else `<a>word </a>` spans to the line's
                    // end, underline and all).
                    var keep = lb + 1;
                    while (keep < pending.items.len and pending.items[keep].item.kind == .inline_close) keep += 1;
                    consumed = pending.items[keep - 1].item_index_after;
                    pending.items.len = keep;
                    line_open.clearRetainingCapacity();
                    try line_open.appendSlice(sa(l), open_stack.items);
                    for (pending.items) |pi| {
                        if (pi.item.kind == .inline_open) try line_open.append(sa(l), pi.item.box);
                        if (pi.item.kind == .inline_close and line_open.items.len > 0) line_open.items.len -= 1;
                    }
                }
                break;
            }
            if (!fits and pending.items.len == 0 and it.kind == .text) {
                // Nothing fits on this line: if floats narrow it, move
                // below them; else the word overflows.
                if (nextFloatEdge(l, bfc, y)) |ny| if (bounds.left > cx or bounds.right < cx + cw) {
                    y = ny;
                    continue;
                };
            }
            try pending.append(sa(l), .{ .item = it, .x = x, .item_index_after = consumed + 1 });
            x += it.w;
            if (it.kind == .space and !it.no_break) last_break = pending.items.len - 1;
            if (it.kind == .text and !it.no_break and (it.break_after or endsWithCjk(it.text) or endsWithBreakAfter(it.text))) last_break = pending.items.len - 1;
            if (it.kind == .atomic and atomicWraps(l, it.box)) last_break = pending.items.len - 1;
            if (it.kind == .inline_open) try line_open.append(sa(l), it.box);
            if (it.kind == .inline_close) {
                if (line_open.items.len > 0) line_open.items.len -= 1;
            }
            consumed += 1;
        }
        // Trailing collapsible spaces come off the line — also one just
        // inside a closing inline box (`<a>text </a>`, whose underline
        // would otherwise run on under it).
        while (pending.items.len > 0) {
            var k = pending.items.len;
            while (k > 0 and (pending.items[k - 1].item.kind == .inline_close or pending.items[k - 1].item.kind == .inline_open)) k -= 1;
            if (k == 0) break;
            const last = pending.items[k - 1];
            if (last.item.kind == .space and !last.item.no_break and last.item.text.len == 1 and l.get(last.item.box).style.white_space != .pre_wrap) {
                // Later items shift left by the space's width.
                const w = last.item.w;
                _ = pending.orderedRemove(k - 1);
                for (pending.items[k - 1 ..]) |*q| q.x -= w;
            } else break;
        }
        // Floats met on this line go beside it (or below it if they do
        // not fit), then the line is measured against them again.
        var refit = false;
        for (float_here.items) |fid| {
            const line_w = if (pending.items.len > 0) pending.items[pending.items.len - 1].x + pending.items[pending.items.len - 1].item.w - line_x else 0;
            const start_y = y;
            try placeFloat(l, fid, bfc, cx, cw, start_y);
            const nb = floatBounds(l, bfc, y, y + strut_lh, cx, cx + cw);
            if (nb.right - nb.left < line_w) {
                // No room beside: the float goes below this line.
                const rec = &l.floats.items[l.floats.items.len - 1];
                const dy = (y + strut_lh) - rec.y;
                try moveBox(l, fid, 0, dy);
                rec.y += dy;
            } else refit = true;
        }
        if (refit and pending.items.len > 0) {
            // Re-run this line with the narrowed bounds.
            const nb = floatBounds(l, bfc, y, y + strut_lh, cx, cx + cw);
            if (nb.left != bounds.left or nb.right != bounds.right) continue;
        }
        i = consumed;
        if (pending.items.len == 0 and !forced and i >= items.len) break;
        // The line's height and baseline from its fragments. The strut
        // (the container's own font and line height) holds every line
        // open — except in quirks mode, where a line whose text is all
        // inside inline boxes (or that has none: a picture alone) is only
        // as tall as what it holds (the line height calculation quirk).
        var strut = true;
        if (l.doc.quirks != .no_quirks) {
            strut = forced and pending.items.len == 0;
            for (pending.items) |p| if ((p.item.kind == .text or p.item.kind == .space or p.item.kind == .marker) and l.get(p.item.box).parent == id) {
                strut = true;
            };
        }
        var above: f64 = if (strut) strut_m.ascent + (strut_lh - (strut_m.ascent + strut_m.descent)) / 2 else 0;
        var below: f64 = if (strut) strut_lh - above else 0;
        if (pending.items.len == 0 and forced) {
            // An empty line still has the strut's height.
        }
        const first_frag: u32 = @intCast(l.fragments.len);
        for (pending.items) |p| {
            const it = p.item;
            const ib = l.get(it.box);
            switch (it.kind) {
                .text, .space, .marker => {
                    const lh = ib.style.lineHeightPx();
                    const half = (lh - it.h) / 2;
                    // A fragment sits `shift` above the baseline (placed
                    // below at baseline - shift - its own ascent).
                    const shift = baselineShift(ib.style, it.h, it.baseline);
                    // `line-height: normal` holds every face the text is
                    // set in: a fallback face taller than the font's own
                    // grows the line by what it adds (CSS Inline 3's
                    // "normal" uses each used font's metrics; Chrome).
                    const grow = ib.style.line_height == .normal;
                    above = @max(above, it.baseline + half + shift + if (grow) it.grow_above else 0);
                    below = @max(below, (it.h - it.baseline) + half - shift + if (grow) it.grow_below else 0);
                },
                .atomic => {
                    const va = ib.style.vertical_align;
                    switch (va) {
                        .top, .bottom => {},
                        else => {
                            const shift = baselineShift(ib.style, it.h, it.baseline);
                            above = @max(above, it.baseline + shift);
                            below = @max(below, it.h - it.baseline - shift);
                        },
                    }
                },
                else => {},
            }
        }
        var line_h = above + below;
        for (pending.items) |p| if (p.item.kind == .atomic and (p.item.box != 0) and (l.get(p.item.box).style.vertical_align == .top or l.get(p.item.box).style.vertical_align == .bottom)) {
            line_h = @max(line_h, p.item.h);
        };
        const baseline = y + above;
        // Horizontal alignment.
        var used: f64 = if (pending.items.len > 0) pending.items[pending.items.len - 1].x + pending.items[pending.items.len - 1].item.w - line_x else 0;
        avail = bounds.right - line_x - (if (para_rtl) indent else 0);
        var shift_x: f64 = 0;
        var justify_extra: f64 = 0;
        const last_line = i >= items.len or forced;
        // `start` and `end` by the paragraph's direction; a line too long
        // for its box overflows at its end (CSS Text 3 §7.1): leftwards
        // in a right-to-left paragraph.
        const Side = enum { left, right, center, justify };
        const side: Side = switch (st.text_align) {
            .left => .left,
            .right => .right,
            .center, ._webkit_center => .center,
            .start => if (para_rtl) .right else .left,
            .end => if (para_rtl) .left else .right,
            .justify => if (last_line) (if (para_rtl) .right else .left) else .justify,
        };
        switch (side) {
            .right => shift_x = @max(0, avail - used),
            .center => shift_x = @max(0, (avail - used) / 2),
            .justify => {
                var spaces: f64 = 0;
                for (pending.items) |p| if (p.item.kind == .space) {
                    spaces += 1;
                };
                if (spaces > 0) justify_extra = @max(0, avail - used) / spaces;
                if (para_rtl and spaces == 0) shift_x = @max(0, avail - used);
            },
            .left => {},
        }
        if (para_rtl and used > avail) shift_x = avail - used;
        // Bidi: the line's items in display order (L1, L2), each inline
        // box cut into the pieces reordering leaves it in.
        const placed: ?BidiLine = if (bidi_on) try placeBidiLine(l, id, pending.items, if (para_rtl) 1 else 0, justify_extra) else null;
        if (placed) |pl| used = pl.used - (if (justify_extra > 0) justify_extra * spaceCount(pending.items) else 0);
        var extra_so_far: f64 = 0;
        for (pending.items, 0..) |p, pk| {
            const it = p.item;
            const ib = l.get(it.box);
            var fx = p.x + shift_x + extra_so_far;
            if (placed) |pl| fx = line_x + shift_x + pl.x[pk];
            if (it.kind == .space) extra_so_far += justify_extra;
            const fw = if (it.kind == .space) it.w + justify_extra else it.w;
            switch (it.kind) {
                .text, .space, .marker => {
                    const shift = baselineShift(ib.style, it.h, it.baseline);
                    try l.fragments.append(l.a, .{ .box = it.box, .kind = if (it.kind == .marker) .marker else .text, .x = fx, .y = baseline - shift - it.baseline, .w = fw, .h = it.h, .baseline = baseline - shift, .text = it.text, .level = it.level });
                },
                .atomic => {
                    const va = ib.style.vertical_align;
                    const top: f64 = switch (va) {
                        .top => y,
                        .bottom => y + line_h - it.h,
                        else => baseline - baselineShift(ib.style, it.h, it.baseline) - it.baseline,
                    };
                    try moveBox(l, it.box, fx + ib.margin[3] - ib.x, top + ib.margin[0] - ib.y);
                    try l.fragments.append(l.a, .{ .box = it.box, .kind = .atomic, .x = fx, .y = top, .w = fw, .h = it.h, .baseline = baseline });
                },
                .inline_open => try l.fragments.append(l.a, .{ .box = it.box, .kind = .inline_open, .x = fx, .y = y, .w = fw, .h = line_h, .baseline = baseline }),
                .inline_close => try l.fragments.append(l.a, .{ .box = it.box, .kind = .inline_close, .x = fx, .y = y, .w = fw, .h = line_h, .baseline = baseline }),
                else => {},
            }
            _ = &fx;
        }
        // Inline boxes spanning this line: one span fragment each, from
        // its open (or the line start) to its close (or the line end) —
        // with bidi, one for each piece reordering made of it.
        if (placed) |pl| {
            for (pl.spans) |sp| try appendSpan(l, sp.box, line_x + shift_x + sp.x0, line_x + shift_x + sp.x1, baseline, sp.left, sp.right);
        } else try spanFragments(l, id, first_frag, line_x + shift_x, line_x + shift_x + used + extra_so_far, y, line_h, baseline);
        used = used;
        stat_lines += 1;
        if (b.lines.items.len == b.lines.capacity) stat_line_growth += 1;
        // Gathered in the scratch and copied out as long as it is below:
        // a list grown line by line in the arena kept a line's room spare
        // and each growth's buffer behind (21 bytes a box on the streamed
        // page, 2026-12-20).
        try b.lines.append(sa(l), .{ .x = line_x, .y = y, .w = avail, .h = line_h, .baseline = baseline, .first_frag = first_frag, .frag_count = @intCast(l.fragments.len - first_frag) });
        // Inline boxes still open carry to the next line.
        open_stack.clearRetainingCapacity();
        try open_stack.appendSlice(sa(l), line_open.items);
        y += line_h;
        first_line = false;
        if (i >= items.len and !forced) break;
        if (i >= items.len and forced and pending.items.len == 0) break;
    }
    if (b.lines.items.len > 0 and scratchOwns(l, std.mem.sliceAsBytes(b.lines.items))) b.lines = .fromOwnedSlice(try l.a.dupe(Line, b.lines.items));
    // An outside marker sits before the first line: at its left, or at
    // its right in a right-to-left list item, read as a right-to-left
    // label (" .1").
    if (b.marker_text.len > 0 and st.list_style_position == .outside and b.lines.items.len > 0) {
        const font = fontOf(st);
        const m = l.fonts.metrics(font);
        const rtl = st.direction == .rtl;
        const mtext = try visualText(l, b.marker_text, rtl);
        const mw = l.fonts.advance(font, mtext);
        const ln = b.lines.items[0];
        try l.fragments.append(l.a, .{ .box = id, .kind = .marker, .x = if (rtl) ln.x + ln.w else ln.x - mw, .y = ln.baseline - m.ascent, .w = mw, .h = m.ascent + m.descent, .baseline = ln.baseline, .text = mtext, .level = @intFromBool(rtl) });
        b.lines.items[0].frag_count += 1;
        // Fragments must be contiguous per line: this one is appended
        // after the first line's, which is fine only when it is the last
        // line too; otherwise swap it into place.
        if (b.lines.items.len > 1) {
            const last_idx = l.fragments.len - 1;
            const want = ln.first_frag + ln.frag_count - 1;
            const moved = l.fragments.get(last_idx).*;
            var k = last_idx;
            while (k > want) : (k -= 1) l.fragments.at(k).* = l.fragments.get(k - 1).*;
            l.fragments.at(want).* = moved;
            for (b.lines.items[1..]) |*later| later.first_frag += 1;
        }
    }
    // Relatively positioned inline boxes: what is inside them moves by
    // their offsets (an atomic inline's box with its fragment).
    const rel_h: f64 = if (st.height == .px) st.height.px else 0;
    const definite = st.height != .auto;
    for (l.box(id).lines.items) |ln| for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
        const f = l.fragments.at(fi);
        const from = if (f.kind == .atomic) l.get(f.box).parent else f.box;
        const off = inlineOffset(l, from, cw, rel_h, definite);
        if (off[0] == 0 and off[1] == 0) continue;
        f.x += off[0];
        f.y += off[1];
        if (f.kind == .atomic) try moveBox(l, f.box, off[0], off[1]);
    };
    return y - b.contentY();
}

/// The relative offsets of the inline boxes from `from` up to the block
/// container, summed.
fn inlineOffset(l: *const Layout, from: ?BoxId, cb_w: f64, cb_h: f64, definite: bool) [2]f64 {
    var off: [2]f64 = .{ 0, 0 };
    var cur = from;
    while (cur) |c| : (cur = l.get(c).parent) {
        const b = l.get(c);
        if (b.kind != .inline_box and b.kind != .text) break;
        if (b.kind == .inline_box and b.style.position == .relative) {
            const st = b.style;
            off[0] += resolveLA(st.inset[3], cb_w) orelse -(resolveLA(st.inset[1], cb_w) orelse 0);
            off[1] += relativeInset(st.inset[0], cb_h, definite) orelse -(relativeInset(st.inset[2], cb_h, definite) orelse 0);
        }
    }
    return off;
}

/// A block split out of a relatively positioned inline (`splitInlines`
/// made it the container's child): the inline's offsets, found through
/// the document's parents between the block and the container.
fn splitAncestorOffset(l: *const Layout, id: BoxId, cb_w: f64) [2]f64 {
    var off: [2]f64 = .{ 0, 0 };
    const b = l.get(id);
    const node = b.node orelse return off;
    const container = b.parent orelse return off;
    const cb = l.get(container);
    const cnode = cb.node;
    const cb_h: f64 = if (cb.style.height == .px) cb.style.height.px else 0;
    const definite = cb.style.height != .auto;
    var cur = l.doc.flatParent(node);
    var depth: usize = 0;
    while (cur) |n| : (cur = l.doc.flatParent(n)) {
        if (cnode != null and n == cnode.?) break;
        depth += 1;
        if (depth > 32) break;
        if (l.doc.get(n).kind != .element or n >= l.styles.computed.len) continue;
        const st = l.styles.get(n);
        if (st.position == .relative and st.display == .@"inline") {
            off[0] += resolveLA(st.inset[3], cb_w) orelse -(resolveLA(st.inset[1], cb_w) orelse 0);
            off[1] += relativeInset(st.inset[0], cb_h, definite) orelse -(relativeInset(st.inset[2], cb_h, definite) orelse 0);
        }
    }
    return off;
}

/// Whether the white-space around an atomic inline lets a line wrap
/// beside it: its parent's (CSS Text 3 §5.1 gives the choice to the
/// nearest common ancestor of the two sides; Google's Sign in button is
/// `white-space: normal` inside a `nowrap` bar).
fn atomicWraps(l: *const Layout, id: BoxId) bool {
    const p = l.get(id).parent orelse return true;
    const ws = l.get(p).style.white_space;
    return ws != .nowrap and ws != .pre;
}

/// Whether a line may wrap just before this item: an atomic inline in
/// wrapping white-space, or a word that starts with an ideograph.
fn wrapsBefore(l: *const Layout, it: Item) bool {
    return switch (it.kind) {
        .atomic => atomicWraps(l, it.box),
        .text => !it.no_break and startsWithCjk(it.text),
        else => false,
    };
}

fn startsWithCjk(text: []const u8) bool {
    if (text.len == 0) return false;
    const cl = ui.typeface.utf8Len(text[0]);
    const cp = std.unicode.utf8Decode(text[0..@min(cl, text.len)]) catch return false;
    return isCjk(cp);
}

fn endsWithCjk(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = text.len - 1;
    while (i > 0 and (text[i] & 0xc0) == 0x80) i -= 1;
    const cp = std.unicode.utf8Decode(text[i..]) catch return false;
    return isCjk(cp);
}

/// How far above the baseline a fragment's own baseline sits, from
/// `vertical-align`.
fn baselineShift(st: *const Computed, h: f64, baseline: f64) f64 {
    return switch (st.vertical_align) {
        .baseline, .top, .bottom => 0,
        .sub => -st.font_size * 0.3,
        .super => st.font_size * 0.3,
        .middle => (h / 2 - baseline) + st.font_size * 0.25,
        .text_top => baseline - st.font_size * 0.8,
        .text_bottom => -((h - baseline) - st.font_size * 0.2),
        .length => |lp| resolveLP(lp, st.lineHeightPx()),
    };
}

/// One inline box's span on a line, `[x0, x1)`, with its left and right
/// edges drawn where they are its own (`o` and `c` in its text).
fn appendSpan(l: *Layout, bid: BoxId, x0: f64, x1: f64, baseline: f64, left: bool, right: bool) Error!void {
    const ib = l.get(bid);
    const m = l.fonts.metrics(fontOf(ib.style));
    const top = baseline - m.ascent - ib.padding[0] - ib.border[0];
    const bottom = baseline + m.descent + ib.padding[2] + ib.border[2];
    try l.fragments.append(l.a, .{ .box = bid, .kind = .inline_span, .x = x0, .y = top, .w = @max(0, x1 - x0), .h = bottom - top, .baseline = baseline, .text = if (left) (if (right) "oc" else "o") else (if (right) "c" else "") });
}

fn spaceCount(items: []const Pending) f64 {
    var n: f64 = 0;
    for (items) |p| if (p.item.kind == .space) {
        n += 1;
    };
    return n;
}

/// A bidi line placed: each pending item's x from the line's start, the
/// width used, and the inline boxes' pieces.
const BidiLine = struct { x: []f64, used: f64, spans: []const BidiSpan };
const BidiSpan = struct { box: BoxId, x0: f64, x1: f64, left: bool, right: bool };

/// Reorder one line (UAX #9 L1 and L2 over its items, each of one
/// level) and place it from the left. Inline boxes are not reordered as
/// items: each content item knows the boxes around it, and walking the
/// line in display order a box opens where it first appears and closes
/// where its run of items ends, so a box that reordering splits becomes
/// several pieces. A box's left edge (margin, border, padding) is drawn
/// on its leftmost piece and only on the line where that edge is its own
/// — the start edge of a left-to-right box where it opens, the end edge
/// of a right-to-left one where it closes — and its right edge likewise
/// (CSS 2.1 §9.10, Writing Modes 3 §2.4.4). An inline box with no content
/// on the line stands as an empty item where it opens.
fn placeBidiLine(l: *Layout, id: BoxId, items: []Pending, base: u8, justify: f64) Error!BidiLine {
    const a = sa(l);
    const n = items.len;
    // L1: whitespace at the line's end takes the paragraph's level.
    var k = n;
    while (k > 0) {
        k -= 1;
        const it = &items[k].item;
        if (it.kind == .inline_open or it.kind == .inline_close) continue;
        if (it.kind != .space) break;
        it.level = base;
    }
    const Unit = struct { item: ?usize, level: u8, chain: []const BoxId };
    var units: std.ArrayList(Unit) = .empty;
    // The inline boxes this line touches, with whether each opens and
    // closes on it.
    const Seen = struct { box: BoxId, opens: bool = false, closes: bool = false, has: bool = false, first: usize = 0, last: usize = 0 };
    var seen: std.ArrayList(Seen) = .empty;
    const find = struct {
        fn f(list: []Seen, b: BoxId) ?*Seen {
            for (list) |*e| if (e.box == b) return e;
            return null;
        }
    }.f;
    var last_level: u8 = base;
    for (items, 0..) |p, pk| {
        const it = p.item;
        switch (it.kind) {
            .inline_open, .inline_close => {
                const e = find(seen.items, it.box) orelse blk: {
                    try seen.append(a, .{ .box = it.box });
                    break :blk &seen.items[seen.items.len - 1];
                };
                if (it.kind == .inline_open) e.opens = true else e.closes = true;
                continue;
            },
            .br, .newline => continue,
            else => {},
        }
        // The inline boxes around the item, outermost first.
        const from: ?BoxId = if (it.kind == .marker) null else l.get(it.box).parent;
        const chain = try inlineChain(l, id, from, null);
        try units.append(a, .{ .item = pk, .level = it.level, .chain = chain });
        last_level = it.level;
    }
    // Boxes with no content here: an empty item each, where they first
    // appear, so their edges are placed (an icon drawn by its padding).
    for (seen.items) |*e| {
        for (units.items) |u| for (u.chain) |cb| if (cb == e.box) {
            e.has = true;
        };
    }
    for (seen.items) |e| if (!e.has) {
        // Where it appears in the line: after the units before it.
        var at: usize = 0;
        var lvl: u8 = base;
        for (items, 0..) |p, pk| {
            if (p.item.box == e.box and (p.item.kind == .inline_open or p.item.kind == .inline_close)) break;
            while (at < units.items.len and units.items[at].item == null) at += 1;
            if (at < units.items.len and units.items[at].item == pk) {
                lvl = units.items[at].level;
                at += 1;
            }
        }
        const chain = try inlineChain(l, id, l.get(e.box).parent, e.box);
        try units.insert(a, at, .{ .item = null, .level = lvl, .chain = chain });
    };
    // L2: display order.
    const order = try a.alloc(usize, units.items.len);
    for (order, 0..) |*o, j| o.* = j;
    var hi: u8 = 0;
    var lo_odd: u8 = 255;
    for (units.items) |u| {
        hi = @max(hi, u.level);
        if (u.level & 1 == 1) lo_odd = @min(lo_odd, u.level);
    }
    if (lo_odd != 255) {
        var lvl = hi;
        while (lvl >= lo_odd) : (lvl -= 1) {
            var j: usize = 0;
            while (j < order.len) {
                if (units.items[order[j]].level < lvl) {
                    j += 1;
                    continue;
                }
                var e = j;
                while (e < order.len and units.items[order[e]].level >= lvl) e += 1;
                std.mem.reverse(usize, order[j..e]);
                j = e;
            }
            if (lvl == 0) break;
        }
    }
    // Each box's first and last place in display order.
    for (seen.items) |*e| e.has = false;
    for (order, 0..) |uix, vi| for (units.items[uix].chain) |cb| {
        const e = find(seen.items, cb) orelse blk: {
            // Open from an earlier line and closing on a later one.
            try seen.append(a, .{ .box = cb, .first = vi });
            break :blk &seen.items[seen.items.len - 1];
        };
        if (!e.has or vi < e.first) e.first = vi;
        e.has = true;
        e.last = @max(e.last, vi);
    };
    const xs = try a.alloc(f64, n);
    @memset(xs, 0);
    var spans: std.ArrayList(BidiSpan) = .empty;
    const Open = struct { box: BoxId, x0: f64, left: bool };
    var stack: std.ArrayList(Open) = .empty;
    var x: f64 = 0;
    for (0..order.len + 1) |vi| {
        const chain: []const BoxId = if (vi < order.len) units.items[order[vi]].chain else &.{};
        var common: usize = 0;
        while (common < stack.items.len and common < chain.len and stack.items[common].box == chain[common]) common += 1;
        while (stack.items.len > common) {
            const o = stack.pop().?;
            const e = find(seen.items, o.box).?;
            const bx = l.get(o.box);
            const rtl_box = bx.style.direction == .rtl;
            const right = e.last + 1 == vi and (if (rtl_box) e.opens else e.closes);
            if (right) x += bx.margin[1] + bx.border[1] + bx.padding[1];
            try spans.append(a, .{ .box = o.box, .x0 = o.x0, .x1 = x, .left = o.left, .right = right });
        }
        if (vi == order.len) break;
        for (chain[common..]) |cb| {
            const e = find(seen.items, cb).?;
            const bx = l.get(cb);
            const rtl_box = bx.style.direction == .rtl;
            const left = e.first == vi and (if (rtl_box) e.closes else e.opens);
            const x0 = x;
            if (left) x += bx.margin[3] + bx.border[3] + bx.padding[3];
            try stack.append(a, .{ .box = cb, .x0 = x0, .left = left });
        }
        const u = units.items[order[vi]];
        if (u.item) |pk| {
            xs[pk] = x;
            x += items[pk].item.w;
            if (items[pk].item.kind == .space) x += justify;
        }
    }
    // An inline box's own open and close items stand where its first
    // piece begins (nothing draws them; spans carry the edges).
    for (items, 0..) |p, pk| if (p.item.kind == .inline_open or p.item.kind == .inline_close) {
        for (spans.items) |sp| if (sp.box == p.item.box) {
            xs[pk] = sp.x0;
            break;
        };
    };
    return .{ .x = xs, .used = x, .spans = spans.items };
}

/// The inline boxes from `from` up to the block `id`, outermost first,
/// then `last` if given.
fn inlineChain(l: *Layout, id: BoxId, from: ?BoxId, last: ?BoxId) Error![]const BoxId {
    var n: usize = @intFromBool(last != null);
    var p = from;
    while (p) |pid| : (p = l.get(pid).parent) {
        if (pid == id or l.get(pid).kind != .inline_box) break;
        n += 1;
    }
    const out = try sa(l).alloc(BoxId, n);
    var k = n;
    if (last) |lb| {
        k -= 1;
        out[k] = lb;
    }
    p = from;
    while (p) |pid| : (p = l.get(pid).parent) {
        if (pid == id or l.get(pid).kind != .inline_box) break;
        k -= 1;
        out[k] = pid;
    }
    return out;
}

/// For each inline box with content on this line, a span fragment from
/// its open fragment (or the line start, when it opened earlier) to its
/// close fragment (or the line end).
noinline fn spanFragments(l: *Layout, container: BoxId, first_frag: u32, line_start: f64, line_end: f64, y: f64, h: f64, baseline: f64) Error!void {
    _ = container;
    // The line's fragments are the range [first_frag, last_frag) of the
    // list; the spans appended below join the same list past it.
    const last_frag = l.fragments.len;
    // Boxes seen on this line, in order of first appearance.
    // The line's boxes seen so far: scratch, released with the line.
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    var seen: std.ArrayList(BoxId) = .empty;
    for (first_frag..last_frag) |fi| {
        const f = l.fragments.get(fi);
        const fb = l.get(f.box);
        // An inline box is any ancestor inline of a fragment up to the
        // container; spans cover the box's own open/close and its content.
        var p: ?BoxId = if (f.kind == .inline_open or f.kind == .inline_close) f.box else fb.parent;
        if (f.kind == .text or f.kind == .atomic) p = fb.parent;
        while (p) |pid| : (p = l.get(pid).parent) {
            const pb = l.get(pid);
            if (pb.kind != .inline_box) break;
            var known = false;
            for (seen.items) |s| if (s == pid) {
                known = true;
            };
            if (!known) try seen.append(sa(l), pid);
        }
        if (f.kind == .inline_open or f.kind == .inline_close) {
            var known = false;
            for (seen.items) |s| if (s == f.box) {
                known = true;
            };
            if (!known) try seen.append(sa(l), f.box);
        }
    }
    for (seen.items) |bid| {
        var x0 = line_start;
        var x1 = line_end;
        var opened = false;
        var closed = false;
        for (first_frag..last_frag) |fi| {
            const f = l.fragments.get(fi);
            if (f.box == bid and f.kind == .inline_open) {
                x0 = f.x;
                opened = true;
            }
            if (f.box == bid and f.kind == .inline_close) {
                x1 = f.x + f.w;
                closed = true;
            }
        }
        if (!opened or !closed) {
            // Extend to the box's content extent on this line.
            var lo: ?f64 = null;
            var hi: ?f64 = null;
            for (first_frag..last_frag) |fi| {
                const f = l.fragments.get(fi);
                if (!isInsideInline(l, f.box, bid)) continue;
                lo = if (lo) |v| @min(v, f.x) else f.x;
                hi = if (hi) |v| @max(v, f.x + f.w) else f.x + f.w;
            }
            if (!opened) x0 = lo orelse x0;
            if (!closed) x1 = hi orelse x1;
        }
        const ib = l.get(bid);
        const font = fontOf(ib.style);
        const m = l.fonts.metrics(font);
        const top = baseline - m.ascent - ib.padding[0] - ib.border[0];
        const bottom = baseline + m.descent + ib.padding[2] + ib.border[2];
        _ = y;
        _ = h;
        try l.fragments.append(l.a, .{ .box = bid, .kind = .inline_span, .x = x0, .y = top, .w = @max(0, x1 - x0), .h = bottom - top, .baseline = baseline, .text = if (opened) (if (closed) "oc" else "o") else (if (closed) "c" else "") });
    }
}

fn isInsideInline(l: *const Layout, frag_box: BoxId, inline_box: BoxId) bool {
    var p: ?BoxId = frag_box;
    while (p) |pid| : (p = l.get(pid).parent) if (pid == inline_box) return true;
    return false;
}

// ------------------------------------------------------------- flexbox

/// One flex item while its line is being built.
const FlexItem = struct {
    box: BoxId,
    /// The flex base size (inner main size before flexing) and the
    /// hypothetical one (clamped by min/max).
    base: f64,
    hyp: f64,
    /// Min and max inner main sizes.
    min: f64,
    max: f64,
    /// Outer edges on the main axis (margins + padding + border), with
    /// auto margins counted as zero, and how many main margins are auto.
    outer: f64,
    auto_main: u8,
    /// The result of flexing: the inner main size.
    main: f64 = 0,
    frozen: bool = false,
    /// The item's cross size (outer, margins included) once laid out.
    cross: f64 = 0,
};

const FlexLine = struct { first: usize, count: usize, cross: f64 = 0, main_used: f64 = 0 };

/// Lay out a flex container's items (CSS Flexbox Level 1, single and
/// multi-line): base sizes, line breaking, flexible lengths with min/max
/// clamping, cross sizes, `align-content`, `justify-content` with auto
/// margins absorbing free space, `align-items`/`align-self` including
/// stretch, `order`, gaps, and the reverse directions. Baseline
/// alignment is taken as flex-start. Returns the content height.
fn layoutFlexContents(l: *Layout, id: BoxId, cb_w: f64) Error!f64 {
    const container = l.box(id);
    const st = container.style;
    const row = st.flex_direction == .row or st.flex_direction == .row_reverse;
    // A row's main start is the inline start: the right of a
    // right-to-left container (Flexbox §2), so `row` there runs leftwards.
    const reverse_main = (st.flex_direction == .row_reverse or st.flex_direction == .column_reverse) != (row and st.direction == .rtl);
    const content_w = container.contentW();
    // The container's definite height, when it has one: the column's
    // main size and the row's cross size to align against.
    const parent_h: ?f64 = if (container.parent) |p| definiteContentH(l, p) else null;
    var definite_h: ?f64 = null;
    if (st.height == .px) definite_h = st.height.px - (if (st.box_sizing == .border_box) verticalExtras(container) else 0);
    if ((st.height == .percent or st.height == .calc) and parent_h != null) definite_h = resolveLA(st.height, parent_h.?).? - (if (st.box_sizing == .border_box) verticalExtras(container) else 0);
    if (container.stretched_h) |h| definite_h = h;
    const main_avail: ?f64 = if (row) content_w else definite_h;
    const cross_avail: ?f64 = if (row) definite_h else content_w;
    const main_gap = resolveLP(if (row) st.column_gap else st.row_gap, content_w);
    const cross_gap = resolveLP(if (row) st.row_gap else st.column_gap, content_w);

    // The items, in `order`, absolutes set aside.
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    var items: std.ArrayList(FlexItem) = .empty;
    for (container.children.items) |c| {
        const cb = l.box(c);
        if (cb.isPositioned()) {
            try addAbsoluteAt(l, c, flexStatic(id, st, cb.style, row, reverse_main));
            continue;
        }
        // Measured afresh: a stretch from an earlier pass is not this one's.
        cb.stretched_h = null;
        const margins = resolveEdges(cb, cb_w);
        cb.margin = .{ margins[0] orelse 0, margins[1] orelse 0, margins[2] orelse 0, margins[3] orelse 0 };
        const extras = if (row) horizontalExtras(cb) else verticalExtras(cb);
        const main_margins = if (row) cb.margin[1] + cb.margin[3] else cb.margin[0] + cb.margin[2];
        const auto_main: u8 = if (row) @as(u8, @intFromBool(margins[3] == null)) + @intFromBool(margins[1] == null) else @as(u8, @intFromBool(margins[0] == null)) + @intFromBool(margins[2] == null);
        // The flex base size: the basis, else the main size property,
        // else the content's max-content (row) or its laid-out height
        // (column).
        const pref = try preferredWidths(l, c);
        const cross_w_for_measure = if (row) content_w else measureCrossWidth(l, c, content_w, extras);
        var base: ?f64 = null;
        const basis = cb.style.flex_basis;
        const main_prop = if (row) cb.style.width else cb.style.height;
        if (basis != .auto) {
            if (basis == .px) base = basis.px else if (main_avail) |m| base = basis.percent * m / 100;
        }
        if (base == null and main_prop != .auto) {
            if (main_prop == .px) base = main_prop.px else if (main_avail) |m| base = main_prop.percent * m / 100;
        }
        if (base != null and cb.style.box_sizing == .border_box) base = base.? - extras;
        if (base == null) {
            if (row) {
                base = @max(0, pref.max - horizontalExtras(cb));
            } else {
                try layoutFlexItemFor(l, c, 0, 0, cross_w_for_measure, null, true);
                base = cb.h - verticalExtras(cb);
            }
        }
        var min: f64 = 0;
        var max: f64 = std.math.inf(f64);
        if (row) {
            min = resolveLP(cb.style.min_width, cb_w) - (if (cb.style.box_sizing == .border_box) extras else 0);
            // `min-width: auto` on a flex item: the content's min size,
            // no wider than the specified size.
            if (cb.style.min_width == .px and cb.style.min_width.px == 0 and cb.style.overflow_x == .visible) {
                const content = try contentWidths(l, c);
                min = @min(@max(0, content.min - horizontalExtras(cb)), base.?);
            }
            switch (cb.style.max_width) {
                .none => {},
                .px => |x| max = x - (if (cb.style.box_sizing == .border_box) extras else 0),
                .percent => |pc| max = cb_w * pc / 100 - (if (cb.style.box_sizing == .border_box) extras else 0),
                .calc => |m| max = m.of(cb_w) - (if (cb.style.box_sizing == .border_box) extras else 0),
            }
        } else {
            min = resolveLP(cb.style.min_height, parent_h orelse 0) - (if (cb.style.box_sizing == .border_box) extras else 0);
            // `min-height: auto` on a column item: its content's height,
            // no taller than a specified height (GitHub's content, basis
            // 0 in an indefinite column, stayed 0 tall without it).
            if (cb.style.min_height == .px and cb.style.min_height.px == 0 and cb.style.overflow_y == .visible) {
                try layoutFlexItemFor(l, c, 0, 0, cross_w_for_measure, null, true);
                var content_min = @max(0, l.get(c).h - verticalExtras(cb));
                if (cb.style.height == .px) content_min = @min(content_min, cb.style.height.px - (if (cb.style.box_sizing == .border_box) extras else 0));
                min = @max(min, content_min);
            }
            switch (cb.style.max_height) {
                .none => {},
                .px => |x| max = x - (if (cb.style.box_sizing == .border_box) extras else 0),
                .percent => |pc| if (definite_h) |h| {
                    max = h * pc / 100 - (if (cb.style.box_sizing == .border_box) extras else 0);
                },
                .calc => |m| if (definite_h) |h| {
                    max = m.of(h) - (if (cb.style.box_sizing == .border_box) extras else 0);
                },
            }
        }
        min = @max(0, min);
        max = @max(min, max);
        const hyp = @min(@max(base.?, min), max);
        try items.append(sa(l), .{ .box = c, .base = base.?, .hyp = hyp, .min = min, .max = max, .outer = extras + main_margins, .auto_main = auto_main });
    }
    // `order`: a stable sort on the property.
    sorted.stable(FlexItem, items.items, l, struct {
        fn lessThan(ctx: *Layout, x: FlexItem, y: FlexItem) bool {
            return ctx.get(x.box).style.order < ctx.get(y.box).style.order;
        }
    }.lessThan);

    // Lines: everything on one, or as many fit.
    var lines: std.ArrayList(FlexLine) = .empty;
    if (items.items.len > 0) {
        if (st.flex_wrap == .nowrap or main_avail == null) {
            try lines.append(sa(l), .{ .first = 0, .count = items.items.len });
        } else {
            var first: usize = 0;
            var used: f64 = 0;
            for (items.items, 0..) |it, i| {
                const outer = it.hyp + it.outer;
                const with_gap = if (i > first) used + main_gap + outer else outer;
                if (i > first and with_gap > main_avail.? + 0.01) {
                    try lines.append(sa(l), .{ .first = first, .count = i - first });
                    first = i;
                    used = outer;
                } else used = with_gap;
            }
            try lines.append(sa(l), .{ .first = first, .count = items.items.len - first });
        }
    }

    // Flexible lengths per line, then cross sizes.
    for (lines.items) |*line| {
        const slice = items.items[line.first .. line.first + line.count];
        const gaps = main_gap * @as(f64, @floatFromInt(@max(line.count, 1) - 1));
        if (main_avail) |avail| {
            try resolveFlexibleLengths(l, slice, avail - gaps);
        } else for (slice) |*it| {
            it.main = it.hyp;
        }
        // A column of indefinite height: its main size is its content's,
        // clamped by its min- and max-height (§9.2 step 4), and the
        // items flex into that (Reddit's right rail: `min-height` the
        // viewport's, a growing list over footer links at its bottom).
        if (main_avail == null and !row and lines.items.len == 1) {
            var content: f64 = gaps;
            for (slice) |it| content += it.hyp + it.outer;
            const bs = if (st.box_sizing == .border_box) verticalExtras(container) else 0;
            var size = content;
            switch (st.max_height) {
                .none => {},
                .px => |x| size = @min(size, x - bs),
                .percent => |pc| if (parent_h) |ph| {
                    size = @min(size, ph * pc / 100 - bs);
                },
                .calc => |m| if (parent_h != null or m.pct == 0) {
                    size = @min(size, m.of(parent_h orelse 0) - bs);
                },
            }
            size = @max(size, resolveLP(st.min_height, parent_h orelse 0) - bs);
            if (@abs(size - content) > 0.01) try resolveFlexibleLengths(l, slice, size - gaps);
        }
        var used: f64 = gaps;
        for (slice) |it| used += it.main + it.outer;
        line.main_used = used;
        // Each item laid out at its main size; its cross size follows.
        line.cross = 0;
        for (slice) |*it| {
            const cb = l.box(it.box);
            if (row) {
                try layoutFlexItem(l, it.box, 0, 0, it.main, null);
                it.cross = cb.h + cb.margin[0] + cb.margin[2];
            } else {
                const w = measureCrossWidth(l, it.box, content_w, horizontalExtras(cb));
                try layoutFlexItem(l, it.box, 0, 0, w, it.main);
                it.cross = cb.w + cb.margin[1] + cb.margin[3];
            }
            line.cross = @max(line.cross, it.cross);
        }
    }
    // A single line in a container with a definite cross size fills it.
    if (lines.items.len == 1 and cross_avail != null and st.flex_wrap == .nowrap) lines.items[0].cross = cross_avail.?;
    // A single line in one of indefinite height is clamped by the
    // container's min and max height (§9.4 step 8): Reddit's carousel,
    // `max-height: 540px`, stretched its slide to the picture's 933 px.
    if (lines.items.len == 1 and cross_avail == null and st.flex_wrap == .nowrap and row) {
        const bs_extra = if (st.box_sizing == .border_box) verticalExtras(container) else 0;
        const ln = &lines.items[0];
        switch (st.max_height) {
            .none => {},
            .px => |x| ln.cross = @min(ln.cross, x - bs_extra),
            .percent => |pc| if (parent_h) |ph| {
                ln.cross = @min(ln.cross, ph * pc / 100 - bs_extra);
            },
            .calc => |m| if (parent_h != null or m.pct == 0) {
                ln.cross = @min(ln.cross, m.of(parent_h orelse 0) - bs_extra);
            },
        }
        ln.cross = @max(0, @max(ln.cross, resolveLP(st.min_height, parent_h orelse 0) - bs_extra));
    }

    // `align-content`: where the lines go in the cross axis.
    var lines_cross: f64 = 0;
    for (lines.items) |ln| lines_cross += ln.cross;
    const n_lines: f64 = @floatFromInt(lines.items.len);
    lines_cross += cross_gap * @max(n_lines - 1, 0);
    var cross_start: f64 = 0;
    var cross_between: f64 = cross_gap;
    if (cross_avail) |avail| if (lines.items.len > 0) {
        const free = avail - lines_cross;
        switch (st.align_content) {
            .stretch => if (free > 0) {
                for (lines.items) |*ln| ln.cross += free / n_lines;
            },
            .flex_end, .end => cross_start = free,
            .center => cross_start = free / 2,
            .space_between => if (lines.items.len > 1 and free > 0) {
                cross_between += free / (n_lines - 1);
            },
            .space_around => if (free > 0) {
                cross_start = free / n_lines / 2;
                cross_between += free / n_lines;
            },
            .space_evenly => if (free > 0) {
                cross_start = free / (n_lines + 1);
                cross_between += free / (n_lines + 1);
            },
            .flex_start, .start => {},
        }
    };

    // Place: main positions with `justify-content` and auto margins,
    // cross positions with `align-self`, stretch resizing the item.
    const main_origin = if (row) container.contentX() else container.contentY();
    const cross_origin = if (row) container.contentY() else container.contentX();
    var cross_pos = cross_origin + cross_start;
    const wrap_reverse = st.flex_wrap == .wrap_reverse;
    var line_index: usize = 0;
    while (line_index < lines.items.len) : (line_index += 1) {
        const line = lines.items[if (wrap_reverse) lines.items.len - 1 - line_index else line_index];
        const slice = items.items[line.first .. line.first + line.count];
        const avail = main_avail orelse line.main_used;
        var free = @max(0, avail - line.main_used);
        var auto_count: usize = 0;
        for (slice) |it| auto_count += it.auto_main;
        var main_start: f64 = 0;
        var main_between: f64 = main_gap;
        if (auto_count > 0) {
            // Auto margins take the free space; justify-content is moot.
        } else switch (st.justify_content) {
            .flex_start, .start => {},
            .flex_end, .end => main_start = free,
            .center => main_start = free / 2,
            .space_between => if (line.count > 1) {
                main_between += free / @as(f64, @floatFromInt(line.count - 1));
            },
            .space_around => {
                main_start = free / @as(f64, @floatFromInt(line.count)) / 2;
                main_between += free / @as(f64, @floatFromInt(line.count));
            },
            .space_evenly => {
                main_start = free / @as(f64, @floatFromInt(line.count + 1));
                main_between += free / @as(f64, @floatFromInt(line.count + 1));
            },
        }
        const auto_share: f64 = if (auto_count > 0) free / @as(f64, @floatFromInt(auto_count)) else 0;
        if (auto_count > 0) free = 0;
        var pos = main_origin + main_start;
        for (slice, 0..) |*it, k| {
            const cb = l.box(it.box);
            if (k > 0) pos += main_between;
            const margins = resolveEdges(cb, cb_w);
            // Auto main margins get their share now.
            if (row) {
                if (margins[3] == null) cb.margin[3] = auto_share;
                if (margins[1] == null) cb.margin[1] = auto_share;
            } else {
                if (margins[0] == null) cb.margin[0] = auto_share;
                if (margins[2] == null) cb.margin[2] = auto_share;
            }
            const outer_main = it.main + (if (row) horizontalExtras(cb) + cb.margin[1] + cb.margin[3] else verticalExtras(cb) + cb.margin[0] + cb.margin[2]);
            // Cross alignment: the item's own `align-self`, else the
            // container's `align-items` (baseline taken as flex-start).
            const alignment: style.AlignSelf = if (cb.style.align_self != .auto) cb.style.align_self else switch (st.align_items) {
                .stretch, .normal => .stretch,
                .flex_start, .start, .self_start, .baseline, .left => .flex_start,
                .flex_end, .end, .self_end, .right => .flex_end,
                .center => .center,
            };
            const cross_auto_margins = if (row) (margins[0] == null or margins[2] == null) else (margins[1] == null or margins[3] == null);
            var cross_size = it.cross; // outer
            if ((alignment == .stretch or alignment == .normal) and !cross_auto_margins and (if (row) cb.style.height == .auto else cb.style.width == .auto)) {
                cross_size = line.cross;
                if (row) {
                    cb.h = @max(0, line.cross - cb.margin[0] - cb.margin[2]);
                    // The stretched height is definite for the item's
                    // contents: one whose percentage heights would see it
                    // is laid out again at it (css-flexbox-1 §9.4 step 11).
                    // Only those: every stretched item laid out twice
                    // would double the work at each level of nesting.
                    if (percentHeightInside(l, it.box)) {
                        const h = @max(0, cb.h - verticalExtras(cb));
                        cb.stretched_h = h;
                        try layoutFlexItem(l, it.box, cb.x - cb.margin[3], cb.y - cb.margin[0], cb.contentW(), h);
                    }
                } else {
                    // A column item stretches in width: laid out again at it.
                    const w = @max(0, line.cross - cb.margin[1] - cb.margin[3] - horizontalExtras(cb));
                    try layoutFlexItem(l, it.box, 0, 0, w, it.main);
                }
            }
            var cross_offset: f64 = 0;
            if (cross_auto_margins) {
                // Auto cross margins centre (both) or push (one).
                const spare = @max(0, line.cross - it.cross);
                if (row) {
                    if (margins[0] == null and margins[2] == null) cross_offset = spare / 2 else if (margins[0] == null) cross_offset = spare;
                } else {
                    if (margins[3] == null and margins[1] == null) cross_offset = spare / 2 else if (margins[3] == null) cross_offset = spare;
                }
            } else switch (alignment) {
                .flex_end, .end, .self_end, .right => cross_offset = line.cross - cross_size,
                .center => cross_offset = (line.cross - cross_size) / 2,
                else => {},
            }
            // A column's cross start is the inline start: the right of a
            // right-to-left container (`left` and `right` stay physical).
            if (!row and st.direction == .rtl and !cross_auto_margins and alignment != .left and alignment != .right) cross_offset = line.cross - cross_size - cross_offset;
            const main_pos = if (reverse_main) main_origin + avail - (pos - main_origin) - outer_main else pos;
            const x = if (row) main_pos + cb.margin[3] else cross_pos + cross_offset + cb.margin[3];
            const y = if (row) cross_pos + cross_offset + cb.margin[0] else main_pos + cb.margin[0];
            try moveBox(l, it.box, x - cb.x, y - cb.y);
            pos += outer_main;
        }
        cross_pos += line.cross + cross_between;
    }
    if (row) return if (definite_h) |h| h else lines_cross;
    // A column: the main extent, or the definite height.
    if (definite_h) |h| return h;
    var main_extent: f64 = 0;
    for (lines.items) |ln| main_extent = @max(main_extent, ln.main_used);
    return main_extent;
}

/// Whether some box inside `id` takes a percentage of its height: a child
/// whose `height`, `min-height` or `max-height` is a percentage (or a
/// calc() with one), looking through inline boxes and anonymous blocks,
/// which are no containing block of their own. Out-of-flow children are
/// laid out at the end against the finished box.
fn percentHeightInside(l: *const Layout, id: BoxId) bool {
    for (l.get(id).children.items) |c| {
        const cb = l.get(c);
        if (cb.kind == .text or cb.kind == .br or cb.isPositioned()) continue;
        if (cb.kind == .inline_box or cb.kind == .anon_block) {
            if (percentHeightInside(l, c)) return true;
            continue;
        }
        const st = cb.style;
        if (st.height == .percent or (st.height == .calc and st.height.calc.pct != 0)) return true;
        if (st.min_height == .percent or (st.min_height == .calc and st.min_height.calc.pct != 0)) return true;
        if (st.max_height == .percent or (st.max_height == .calc and st.max_height.calc.pct != 0)) return true;
    }
    return false;
}

/// A column item's width before its cross size is known: its `width`,
/// else the container's content width (what stretch will give it).
fn measureCrossWidth(l: *Layout, id: BoxId, content_w: f64, extras: f64) f64 {
    const cb = l.box(id);
    if (resolveLA(cb.style.width, content_w)) |w| return constrainWidth(cb, if (cb.style.box_sizing == .border_box) w - extras else w, content_w);
    return constrainWidth(cb, @max(0, content_w - cb.margin[1] - cb.margin[3] - extras), content_w);
}

/// The flexible lengths algorithm (§9.7) for one line: grow or shrink
/// the unfrozen items into `avail`, clamping by min and max and
/// redistributing until nothing violates.
fn resolveFlexibleLengths(l: *Layout, items: []FlexItem, avail: f64) Error!void {
    var hyp_sum: f64 = 0;
    for (items) |it| hyp_sum += it.hyp + it.outer;
    const growing = hyp_sum < avail;
    for (items) |*it| {
        const cb = l.get(it.box);
        const factor = if (growing) cb.style.flex_grow else cb.style.flex_shrink;
        it.main = it.hyp;
        // Inflexible, or already past what flexing would do to it.
        it.frozen = factor == 0 or (growing and it.base > it.hyp) or (!growing and it.base < it.hyp);
    }
    var rounds: usize = 0;
    while (rounds < 16) : (rounds += 1) {
        var frozen_space: f64 = 0;
        var unfrozen: usize = 0;
        var factor_sum: f64 = 0;
        var scaled_sum: f64 = 0;
        for (items) |it| {
            const cb = l.get(it.box);
            if (it.frozen) {
                frozen_space += it.main + it.outer;
            } else {
                unfrozen += 1;
                frozen_space += it.base + it.outer;
                factor_sum += if (growing) cb.style.flex_grow else cb.style.flex_shrink;
                scaled_sum += cb.style.flex_shrink * it.base;
            }
        }
        if (unfrozen == 0) break;
        var free = avail - frozen_space;
        if (factor_sum > 0 and factor_sum < 1) free *= factor_sum;
        var total_violation: f64 = 0;
        for (items) |*it| {
            if (it.frozen) continue;
            const cb = l.get(it.box);
            var target = it.base;
            if (growing and factor_sum > 0) {
                target = it.base + free * cb.style.flex_grow / factor_sum;
            } else if (!growing and scaled_sum > 0) {
                target = it.base + free * (cb.style.flex_shrink * it.base) / scaled_sum;
            }
            const clamped = @min(@max(target, it.min), it.max);
            total_violation += clamped - target;
            it.main = clamped;
        }
        if (@abs(total_violation) < 0.001) {
            for (items) |*it| it.frozen = true;
            break;
        }
        for (items) |*it| {
            if (it.frozen) continue;
            const cb = l.get(it.box);
            var target = it.base;
            if (growing and factor_sum > 0) {
                target = it.base + free * cb.style.flex_grow / factor_sum;
            } else if (!growing and scaled_sum > 0) {
                target = it.base + free * (cb.style.flex_shrink * it.base) / scaled_sum;
            }
            // Freeze the items clamped in the direction of the total.
            if (total_violation > 0 and it.main > target) it.frozen = true;
            if (total_violation < 0 and it.main < target) it.frozen = true;
        }
    }
}

/// Lay out a flex item as a block of its own formatting context at
/// `content_w`, and at `content_h` when given (a column item's main
/// size); its origin is placed by the caller. An item laid out again
/// (a column item measured, then sized) first drops what its previous
/// layout recorded.
fn layoutFlexItem(l: *Layout, id: BoxId, x: f64, y: f64, content_w: f64, content_h: ?f64) Error!void {
    return layoutFlexItemFor(l, id, x, y, content_w, content_h, false);
}

/// `measure`: the caller reads only the item's height and lays it out
/// again before anything else is read of it (a column's base size, an
/// item's automatic minimum height). Measured so before, with the same
/// inputs and the same subtree, the height stands and nothing in the item
/// is laid out: the layout after it purges what is there.
fn layoutFlexItemFor(l: *Layout, id: BoxId, x: f64, y: f64, content_w: f64, content_h: ?f64, measure: bool) Error!void {
    const b = l.box(id);
    if (b.laid_out) try purgeSubtree(l, id);
    // Its inputs: its sizes, the margins its line gave it, its stretch,
    // the definite height above it, what a relative offset reads.
    const ctx = blk: {
        var h = std.hash.Wyhash.init(12);
        hashF(&h, content_w);
        hashOptF(&h, content_h);
        hashOptF(&h, b.stretched_h);
        h.update(std.mem.asBytes(&b.margin));
        h.update(std.mem.asBytes(&b.padding));
        h.update(std.mem.asBytes(&b.border));
        h.update(&.{@intFromBool(measuring > 0)});
        hashOptF(&h, if (b.parent) |p| definiteContentH(l, p) else null);
        hashRelative(&h, l, id);
        break :blk h.final();
    };
    const ox = x + b.margin[3];
    const oy = y + b.margin[0];
    if (measure) if (measuredBefore(l, id, ctx)) |mh| {
        b.x = ox;
        b.y = oy;
        b.w = content_w + horizontalExtras(b);
        b.h = mh;
        b.laid_out = true;
        l.inc.measures_reused += 1;
        try recordMeasure(l, id, ctx, mh);
        return;
    };
    if (!try reuse(l, id, ctx, ox, oy, id)) {
        b.x = ox;
        b.y = oy;
        b.w = content_w + horizontalExtras(b);
        var inner: Bfc = .{ .root = id };
        try layoutBlockContents(l, id, &inner, content_w);
        if (content_h) |h| b.h = h + verticalExtras(b);
        try recordEntry(l, id, ctx, ox, oy);
    }
    if (measure) try recordMeasure(l, id, ctx, l.get(id).h);
}

/// An out-of-flow box for the end of layout, once however often its
/// container was measured or laid out.
fn addAbsolute(l: *Layout, id: BoxId) Error!void {
    if (l.get(id).style.position == .fixed) l.has_fixed = true;
    for (l.absolutes.items) |ab| if (ab.box == id) return;
    try l.absolutes.append(l.a, .{ .box = id, .cb = containingBlockFor(l, id) });
}

/// `addAbsolute`, with where the box would have been in the flow (the
/// latest layout of its container says).
fn addAbsoluteAt(l: *Layout, id: BoxId, sp: StaticPos) Error!void {
    try addAbsolute(l, id);
    for (l.absolutes.items) |*ab| if (ab.box == id) {
        ab.static = sp;
    };
}

/// A flex container's absolutely positioned child sits where it would
/// as the container's only item (Flexbox §4.1): `justify-content` and
/// its `align-self` (else the container's `align-items`) place it in
/// the content box — a share of the room, since its size comes later.
fn flexStatic(container: BoxId, st: *const Computed, child: *const Computed, row: bool, reverse: bool) StaticPos {
    var main: f64 = switch (st.justify_content) {
        .flex_end, .end => 1,
        .center, .space_around, .space_evenly => 0.5,
        else => 0,
    };
    if (reverse and main != 0.5) main = 1 - main;
    const cross: f64 = if (child.align_self != .auto) switch (child.align_self) {
        .center => 0.5,
        .flex_end, .end, .self_end => 1,
        else => 0,
    } else switch (st.align_items) {
        .center => 0.5,
        .flex_end, .end, .self_end => 1,
        else => 0,
    };
    return .{ .anchor = container, .fx = if (row) main else cross, .fy = if (row) cross else main };
}

/// Forget a subtree's layout records — floats, fragments, lines,
/// baselines — before it is laid out again.
fn purgeSubtree(l: *Layout, root_id: BoxId) Error!void {
    var i: usize = 0;
    while (i < l.floats.items.len) {
        if (isDescendant(l, l.floats.items[i].box, root_id)) {
            _ = l.floats.orderedRemove(i);
        } else i += 1;
    }
    // Absolutes stay: each is listed once (`addAbsolute`) and laid out
    // at the end whatever measured its container.
    try resetLines(l, root_id);
}

/// A subtree's lines go, and the fragments they held die with them —
/// and when the dead ones are the store's newest, the store shrinks
/// back over them. A subtree laid out again was most often laid out
/// last (a container measuring its items, then placing them), so its
/// fragments sit at the end; kept, they piled up to 662,000 dead
/// against 6,600 live on the Guardian's front page, 40 MB the page
/// domain did not have (2026-09-28).
fn resetLines(l: *Layout, id: BoxId) Error!void {
    var low: usize = l.fragments.len;
    try resetLinesFrom(l, id, &low);
    var i = low;
    while (i < l.fragments.len) : (i += 1) if (!l.fragments.get(i).dead) break;
    if (i == l.fragments.len) {
        l.dead_fragments -= @min(l.dead_fragments, l.fragments.len - low);
        l.fragments.len = low;
        return;
    }
    // Dead ones under live ones (a container's items laid out in turn,
    // then again): once they are most of the store, pack the live ones
    // down and renumber every line — 175,000 dead against 6,600 live
    // on the Guardian's front page were 11 MB (2026-09-28).
    if (l.fragments.len >= 4096 and l.dead_fragments > l.fragments.len / 2) compactFragments(l);
}

/// The live fragments packed down in order, every line's first index
/// rewritten (a line's fragments are consecutive, dead or live together).
fn compactFragments(l: *Layout) void {
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    const n = l.fragments.len;
    const dead_before = sa(l).alloc(u32, n) catch (l.a.alloc(u32, n) catch return);
    var dead: u32 = 0;
    for (0..n) |i| {
        dead_before[i] = dead;
        if (l.fragments.get(i).dead) dead += 1;
    }
    for (0..l.boxes.len) |bi| for (l.boxes.at(bi).lines.items) |*ln| {
        if (ln.frag_count > 0) ln.first_frag -= dead_before[ln.first_frag];
    };
    var w: usize = 0;
    for (0..n) |r| {
        const f = l.fragments.get(r).*;
        if (f.dead) continue;
        l.fragments.at(w).* = f;
        w += 1;
    }
    l.fragments.len = w;
    l.dead_fragments = 0;
}

fn resetLinesFrom(l: *Layout, id: BoxId, low: *usize) Error!void {
    const b = l.box(id);
    if (id < l.same.len) l.same[id].copied = false;
    for (b.lines.items) |ln| {
        if (ln.frag_count > 0) low.* = @min(low.*, ln.first_frag);
        for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| l.fragments.at(fi).dead = true;
        l.dead_fragments += ln.frag_count;
    }
    b.lines.clearRetainingCapacity();
    b.laid_out = false;
    for (b.children.items) |c| try resetLinesFrom(l, c, low);
}

/// Whether `id` is `root_id` or below it.
fn isDescendant(l: *const Layout, id: BoxId, root_id: BoxId) bool {
    var p: ?BoxId = id;
    while (p) |pid| : (p = l.get(pid).parent) if (pid == root_id) return true;
    return false;
}

// --------------------------------------------------- incremental layout
//
// DESIGN, "Layout that costs what moved". A layout made from the one
// before (`layoutDocumentFrom`) builds its box tree again, then matches
// each box with its counterpart before (`matchPrev`): the same kind,
// element, content key and style (or one that differs only in what
// paints), and children that match in turn. The layout then runs as from
// scratch, except that at a keyed call — a block in a flow
// (`layoutBlockAt`), an absolutely positioned box (`layoutAbsolute`), a
// flex or grid item (`layoutFlexItem`) — a box whose subtree matched and
// whose inputs hash as they did before (`Entry.ctx`) is copied from the
// layout before, translated by its origin's move, with its lines,
// fragments, floats and the absolutes it registers (`copySubtree`).

/// How a layout was made, in a phrase for a log: "laid out 12 of 4,990
/// boxes (3 subtrees copied, 40 intrinsic widths kept; the widest laid
/// out again: floats beside it, 120 boxes)".
pub fn describeInc(l: *const Layout, buf: []u8) []const u8 {
    const s = l.inc;
    if (l.match.len == 0) return std.fmt.bufPrint(buf, "laid out {d} boxes from scratch ({s})", .{ l.boxes.len, s.whole_why orelse "no layout before" }) catch buf[0..0];
    var wb: [80]u8 = undefined;
    const widest: []const u8 = if (s.widest > 0) std.fmt.bufPrint(&wb, "; the widest laid out again: {s}, {d} boxes", .{ s.widest_why.describe(), s.widest }) catch "" else "";
    return std.fmt.bufPrint(buf, "laid out {d} of {d} boxes ({d} subtrees copied, {d} intrinsic widths and {d} measured heights kept{s}; build {d} us, match {d}, flow {d}, absolutes {d}, settle {d}; copying {d} of the flow and absolutes)", .{ l.boxes.len - s.reused_boxes, l.boxes.len, s.reused, s.widths_reused, s.measures_reused, widest, s.us[0], s.us[1], s.us[2], s.us[3], s.us[4], s.copy_us }) catch buf[0..0];
}

/// What a layout's own structures hold, in bytes, by part: what its
/// memory is made of (a host's measurement: `WEBSHOT_LAYOUTMEM`). The
/// rest of an arena's bytes are what no structure here names — the
/// calls' leavings in a bump arena.
pub const MemCensus = struct {
    boxes: usize = 0,
    box_count: usize = 0,
    children: usize = 0,
    lines: usize = 0,
    line_count: usize = 0,
    fragments: usize = 0,
    fragment_count: usize = 0,
    widths: usize = 0,
    entries: usize = 0,
    entry_count: usize = 0,
    matching: usize = 0,
    lists: usize = 0,
    /// Boxes by kind, and the text and anonymous ones' share.
    kinds: [std.enums.values(Kind).len]usize = @splat(0),
    /// Text boxes whose text is only white space.
    blank_text: usize = 0,
    /// Block-level or atomic boxes no layout placed (`laid_out` false).
    never_placed: usize = 0,
    /// Boxes no walk of the tree from the root reaches: built, then left
    /// out of their parent's children (white space between blocks).
    unreachable_boxes: usize = 0,

    pub fn total(c: MemCensus) usize {
        return c.boxes + c.children + c.lines + c.fragments + c.widths + c.entries + c.matching + c.lists;
    }
};

fn reachedFrom(l: *const Layout, id: BoxId) usize {
    var n: usize = 1;
    for (l.get(id).children.items) |ch| n += reachedFrom(l, ch);
    return n;
}

pub fn memCensus(l: *const Layout) MemCensus {
    var c: MemCensus = .{};
    c.box_count = l.boxes.len;
    c.boxes = l.boxes.capacity() * @sizeOf(Box) + l.boxes.chunks.capacity * @sizeOf(usize);
    for (0..l.boxes.len) |i| {
        const b = l.get(@intCast(i));
        c.children += b.children.capacity * @sizeOf(BoxId);
        c.lines += b.lines.capacity * @sizeOf(Line);
        c.line_count += b.lines.items.len;
        c.kinds[@intFromEnum(b.kind)] += 1;
        if (b.kind == .text and isBlank(b.text)) c.blank_text += 1;
        if ((b.isBlockLevel() or b.kind == .inline_block) and !b.laid_out) c.never_placed += 1;
    }
    c.unreachable_boxes = l.boxes.len -| reachedFrom(l, l.root);
    c.fragment_count = l.fragments.len;
    c.fragments = l.fragments.capacity() * @sizeOf(Fragment);
    c.widths = (l.preferred_widths.capacity() + l.content_widths.capacity()) * @sizeOf(MaybeWidths);
    c.entry_count = l.entries.len;
    c.entries = l.entries.capacity() * @sizeOf(Entry);
    c.matching = l.match.len * @sizeOf(BoxId) + l.same.len * @sizeOf(Same) + l.sizes.len * @sizeOf(u32) + l.old_to_new.len * 4 + l.old_float.len * 4 + l.old_abs.len * 4;
    c.lists = l.absolutes.capacity * @sizeOf(Absolute) + l.floats.capacity * @sizeOf(FloatRec) + l.column_pieces.capacity * @sizeOf(ColumnPiece) + l.column_rows.capacity * @sizeOf(ColumnRow) + l.scratch_buf.len;
    return c;
}

/// Hash a float's bits (an optional one with its presence).
fn hashF(h: *std.hash.Wyhash, v: f64) void {
    h.update(std.mem.asBytes(&v));
}
fn hashOptF(h: *std.hash.Wyhash, v: ?f64) void {
    if (v) |x| {
        h.update("+");
        hashF(h, x);
    } else h.update("-");
}

/// What a relatively positioned box reads above it (`relativeCbHeight`)
/// — or, for an anonymous block, what its children read through it.
fn hashRelative(h: *std.hash.Wyhash, l: *const Layout, id: BoxId) void {
    const b = l.get(id);
    if (b.style.position != .relative and b.kind != .anon_block) return;
    hashF(h, relativeCbHeight(l, id));
    h.update(&.{@intFromBool(relativeCbDefinite(l, id))});
}

/// The inputs of `layoutBlockAt` from outside the box's subtree, hashed:
/// the containing block's width, whether the box is measured, its
/// parent's centring and direction, the definite height above it, its
/// stretch, what a relative offset reads, and the floats beside it — for
/// a formatting context root, where they leave it room at its top; for
/// any other block, none may reach below its top (null: they do, and
/// its layout is not keyed).
fn blockCtx(l: *Layout, id: BoxId, bfc: *const Bfc, cb_x: f64, y: f64, cb_w: f64) ?u64 {
    const b = l.get(id);
    var h = std.hash.Wyhash.init(10);
    hashF(&h, cb_w);
    h.update(&.{ @intFromBool(measuring > 0), @intFromBool(centresBlocks(l, b)), @intFromBool(cbRtl(l, b)) });
    hashOptF(&h, if (b.parent) |p| definiteContentH(l, p) else null);
    hashOptF(&h, b.stretched_h);
    hashRelative(&h, l, id);
    if (isBfcRoot(b) and !b.isFloat()) {
        const bounds = floatBounds(l, bfc, y, y + 1, cb_x, cb_x + cb_w);
        hashF(&h, bounds.left - cb_x);
        hashF(&h, bounds.right - cb_x);
    } else {
        for (l.floats.items) |f| if (f.bfc == bfc.root and f.y + f.h > y) return null;
    }
    return h.final();
}

/// Record what a keyed call was given and left (`Entry`).
fn recordEntry(l: *Layout, id: BoxId, ctx: u64, ox: f64, oy: f64) Error!void {
    if (l.multicol_depth > 0) return;
    const b = l.box(id);
    var e: Entry = .{ .ox = ox, .oy = oy, .ctx = ctx, .x = b.x, .y = b.y, .w = b.w, .h = b.h, .margin = b.margin, .rel_dx = b.rel_dx, .rel_dy = b.rel_dy, .stretched_h = b.stretched_h };
    if (b.entry != no_entry and b.entry < l.entries.len) {
        const old = l.entries.at(b.entry);
        e.m_ok = old.m_ok;
        e.m_ctx = old.m_ctx;
        e.m_h = old.m_h;
        old.* = e;
        return;
    }
    try l.entries.append(l.a, e);
    b.entry = @intCast(l.entries.len - 1);
}

/// Record a measuring call's inputs and the height it gave.
fn recordMeasure(l: *Layout, id: BoxId, ctx: u64, h: f64) Error!void {
    if (l.multicol_depth > 0) return;
    const b = l.box(id);
    if (b.entry == no_entry or b.entry >= l.entries.len) {
        try l.entries.append(l.a, .{ .ox = 0, .oy = 0, .ctx = 0, .x = 0, .y = 0, .w = 0, .h = 0, .margin = @splat(0), .rel_dx = 0, .rel_dy = 0, .stretched_h = null, .main_ok = false });
        b.entry = @intCast(l.entries.len - 1);
    }
    const e = l.entries.at(b.entry);
    e.m_ok = true;
    e.m_ctx = ctx;
    e.m_h = h;
}

/// The height a measuring call with these inputs gave in the layout
/// before, when the box's subtree is as it was.
fn measuredBefore(l: *Layout, id: BoxId, ctx: u64) ?f64 {
    if (id >= l.match.len) return null;
    const o = l.match[id];
    if (o == no_entry or !l.same[id].subtree or l.same[id].multicol or l.multicol_depth > 0) return null;
    const ob = l.prev.?.get(o);
    if (ob.entry == no_entry) return null;
    const e = l.prev.?.entries.get(ob.entry);
    if (!e.m_ok or e.m_ctx != ctx) return null;
    return e.m_h;
}

/// At a keyed call: copy the box's subtree from the layout before when it
/// matched and its inputs hash as they did (`ctx`; null: unkeyed), from
/// origin (`ox`, `oy`). `outer_bfc` is the formatting context floats
/// that leave the subtree join. True when copied.
fn reuse(l: *Layout, id: BoxId, ctx_in: ?u64, ox: f64, oy: f64, outer_bfc: BoxId) Error!bool {
    if (l.match.len == 0 or id >= l.match.len) return false;
    const o = l.match[id];
    if (o == no_entry or !l.same[id].subtree) return false;
    const size = l.sizes[id];
    const ctx = ctx_in orelse {
        l.inc.note(.floats, size);
        return false;
    };
    if (l.same[id].multicol or l.multicol_depth > 0) {
        l.inc.note(.multicol, size);
        return false;
    }
    const p = l.prev.?;
    const ob = p.get(o);
    if (ob.entry == no_entry) {
        l.inc.note(.unkept, size);
        return false;
    }
    const e = p.entries.get(ob.entry);
    if (!e.main_ok) {
        l.inc.note(.unkept, size);
        return false;
    }
    if (e.ctx != ctx) {
        l.inc.note(.inputs, size);
        return false;
    }
    const nb = l.get(id);
    if (nb.laid_out or nb.lines.items.len > 0) {
        l.inc.note(.again, size);
        return false;
    }
    const tc = now();
    try copySubtree(l, id, o, ox - e.ox, oy - e.oy, outer_bfc, e);
    l.inc.copy_us += (now() -| tc) / 1000;
    l.inc.reused += 1;
    return true;
}

/// A fragment's text in the new layout: a slice of its box's text or
/// marker at the same place, else a copy (a transformed case, a bidi
/// run: the layout before's arena may go).
fn copiedText(l: *Layout, nb: *const Box, ob: *const Box, t: []const u8) Error![]const u8 {
    if (t.len == 0) return t;
    const tp = @intFromPtr(t.ptr);
    inline for (.{ "text", "marker_text" }) |f| {
        const src = @field(ob, f);
        const sp = @intFromPtr(src.ptr);
        const dst = @field(nb, f);
        if (src.len > 0 and tp >= sp and tp + t.len <= sp + src.len and dst.len == src.len) return dst[tp - sp ..][0..t.len];
    }
    return l.a.dupe(u8, t);
}

const FragRun = struct { old_first: u32, count: u32, box: BoxId, line: u32 };

/// Copy the subtree at `o` in the layout before onto `n` here (the same
/// tree: `matchPrev` said so), every position moved by (`dx`, `dy`); its
/// root as the keyed call left it (`e`). Absolutely positioned boxes in
/// it are registered as its flow did and laid out at the end as any
/// (their own call may copy them); floats placed in it come with it.
fn copySubtree(l: *Layout, n_root: BoxId, o_root: BoxId, dx: f64, dy: f64, outer_bfc: BoxId, e: *const Entry) Error!void {
    const p = l.prev.?;
    if (l.old_to_new.len == 0) l.old_to_new = try l.a.alloc(BoxId, p.boxes.len);
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    const Pair = struct { n: BoxId, o: BoxId };
    var stack: std.ArrayList(Pair) = .empty;
    var pairs: std.ArrayList(Pair) = .empty;
    var positioned: std.ArrayList(Pair) = .empty;
    try stack.append(sa(l), .{ .n = n_root, .o = o_root });
    while (stack.pop()) |pr| {
        l.old_to_new[pr.o] = pr.n;
        if (pr.n != n_root and p.get(pr.o).isPositioned()) {
            try positioned.append(sa(l), pr);
            continue;
        }
        try pairs.append(sa(l), pr);
        l.same[pr.n].copied = true;
        const nc = l.get(pr.n).children.items;
        const oc = p.get(pr.o).children.items;
        std.debug.assert(nc.len == oc.len);
        var i = nc.len;
        while (i > 0) {
            i -= 1;
            try stack.append(sa(l), .{ .n = nc[i], .o = oc[i] });
        }
    }
    var runs: std.ArrayList(FragRun) = .empty;
    for (pairs.items) |pr| {
        const ob = p.get(pr.o);
        const nb = l.box(pr.n);
        if (pr.n == n_root) {
            nb.x = e.x + dx;
            nb.y = e.y + dy;
            nb.w = e.w;
            nb.h = e.h;
            nb.margin = e.margin;
            nb.rel_dx = e.rel_dx;
            nb.rel_dy = e.rel_dy;
            nb.stretched_h = e.stretched_h;
        } else {
            // A box the layout placed moves with the origin; one it did
            // not (an inline box, text) is where the moves inside the
            // call left it.
            nb.x = if (ob.laid_out) ob.x + dx else ob.x;
            nb.y = if (ob.laid_out) ob.y + dy else ob.y;
            nb.w = ob.w;
            nb.h = ob.h;
            nb.margin = ob.margin;
            nb.rel_dx = ob.rel_dx;
            nb.rel_dy = ob.rel_dy;
            nb.stretched_h = ob.stretched_h;
        }
        nb.padding = ob.padding;
        nb.border = ob.border;
        nb.laid_out = ob.laid_out;
        nb.col_split = ob.col_split;
        nb.multicol = ob.multicol;
        // Its record, for the layout after this one.
        if (ob.entry != no_entry) {
            var ne = p.entries.get(ob.entry).*;
            ne.ox += dx;
            ne.oy += dy;
            ne.x += dx;
            ne.y += dy;
            if (pr.n == n_root) {
                ne.mx = 0;
                ne.my = 0;
            } else {
                ne.mx -= e.mx;
                ne.my -= e.my;
            }
            if (nb.entry != no_entry and nb.entry < l.entries.len) {
                l.entries.at(nb.entry).* = ne;
            } else {
                try l.entries.append(l.a, ne);
                nb.entry = @intCast(l.entries.len - 1);
            }
        } else nb.entry = no_entry;
        // Lines: their fragments are copied below, in the order the
        // layout before made them.
        nb.lines.clearRetainingCapacity();
        try nb.lines.ensureTotalCapacityPrecise(l.a, ob.lines.items.len);
        for (ob.lines.items, 0..) |ln, li| {
            var nl = ln;
            nl.x += dx;
            nl.y += dy;
            nl.baseline += dy;
            nb.lines.appendAssumeCapacity(nl);
            if (ln.frag_count > 0) try runs.append(sa(l), .{ .old_first = ln.first_frag, .count = ln.frag_count, .box = pr.n, .line = @intCast(li) });
        }
        // Its intrinsic widths, when they are its subtree's alone.
        if (l.same[pr.n].widths) try carryWidths(l, p, pr.n, pr.o);
    }
    sorted.stable(FragRun, runs.items, {}, struct {
        fn lt(_: void, x: FragRun, y: FragRun) bool {
            return x.old_first < y.old_first;
        }
    }.lt);
    for (runs.items) |r| {
        const first: u32 = @intCast(l.fragments.len);
        for (r.old_first..r.old_first + r.count) |fi| {
            var f = p.fragments.get(fi).*;
            const ofb = p.get(f.box);
            f.box = l.old_to_new[f.box];
            f.x += dx;
            f.y += dy;
            f.baseline += dy;
            f.text = try copiedText(l, l.get(f.box), ofb, f.text);
            try l.fragments.append(l.a, f);
        }
        l.box(r.box).lines.items[r.line].first_frag = first;
    }
    // Floats placed in its flow: those of a context inside it stay there;
    // those of the context around it join the one around it here.
    if (p.floats.items.len > 0) {
        if (l.old_float.len == 0) {
            l.old_float = try l.a.alloc(u32, p.boxes.len);
            @memset(l.old_float, no_entry);
            for (p.floats.items, 0..) |f, i| l.old_float[f.box] = @intCast(i);
        }
        for (pairs.items) |pr| {
            if (pr.n == n_root) continue;
            const fi = l.old_float[pr.o];
            if (fi == no_entry) continue;
            var f = p.floats.items[fi];
            f.box = pr.n;
            f.x += dx;
            f.y += dy;
            f.bfc = if (isDescendant(p, f.bfc, o_root)) l.old_to_new[f.bfc] else outer_bfc;
            try l.floats.append(l.a, f);
        }
    }
    // Absolutely positioned boxes its flow registered, where it put them.
    if (positioned.items.len > 0) {
        if (l.old_abs.len == 0) {
            l.old_abs = try l.a.alloc(u32, p.boxes.len);
            @memset(l.old_abs, no_entry);
            for (p.absolutes.items, 0..) |ab, i| l.old_abs[ab.box] = @intCast(i);
        }
        for (positioned.items) |pr| {
            const ai = l.old_abs[pr.o];
            if (ai == no_entry) continue;
            var sp = p.absolutes.items[ai].static;
            if (sp.anchor) |an| {
                if (!isDescendant(p, an, o_root)) continue;
                sp.anchor = l.old_to_new[an];
            }
            try addAbsoluteAt(l, pr.n, sp);
        }
    }
}

/// A box's intrinsic widths from the layout before, where it measured
/// them and this one has not.
fn carryWidths(l: *Layout, p: *const Layout, n: BoxId, o: BoxId) Error!void {
    inline for (.{ "preferred_widths", "content_widths" }) |f| {
        const old = &@field(p, f);
        const cache = &@field(l, f);
        if (o < old.len) if (old.get(o).get()) |w| {
            while (cache.len < l.boxes.len) try cache.append(l.a, .none);
            if (cache.get(n).get() == null) {
                cache.at(n).* = .of(w);
                l.inc.widths_reused += 1;
            }
        };
    }
}

/// A direct-mapped memo of style comparisons (old pointer, new pointer):
/// the cascade interns equal styles, so a page has far fewer distinct
/// pairs than boxes.
const StyleMemo = struct {
    const n = 2048;
    keys: [n][2]usize = @splat(.{ 0, 0 }),
    vals: [n]bool = @splat(false),

    fn same(m: *StyleMemo, o: *const Computed, nw: *const Computed) bool {
        if (o == nw) return true;
        const k: [2]usize = .{ @intFromPtr(o), @intFromPtr(nw) };
        const i = (k[0] *% 0x9E3779B97F4A7C15 ^ k[1] *% 0xC2B2AE3D27D4EB4F) >> 53 & (n - 1);
        if (m.keys[i][0] == k[0] and m.keys[i][1] == k[1]) return m.vals[i];
        const v = invalidate.paintOnly(o, nw);
        m.keys[i] = k;
        m.vals[i] = v;
        return v;
    }
};

/// Whether box `n` here and `o` before are alike in themselves (not yet
/// their children): kind, element, flags, content key and style.
fn shallowSame(l: *const Layout, p: *const Layout, memo: *StyleMemo, n: BoxId, o: BoxId) bool {
    const a = l.get(n);
    const b = p.get(o);
    if (a.kind != b.kind or a.node != b.node or a.generated != b.generated or a.split != b.split or a.item != b.item or a.key != b.key) return false;
    if (a.kind == .root) return true;
    if (a.node == null and !a.generated and a.kind != .text) {
        // Anonymous: its style is its parent's inherited values (and a
        // display of its own).
        if (a.style.display != b.style.display) return false;
        const ap = a.parent orelse return false;
        const bp = b.parent orelse return false;
        return memo.same(p.get(bp).style, l.get(ap).style);
    }
    return memo.same(b.style, a.style);
}

/// Whether a box's intrinsic widths read nothing outside its subtree: an
/// inline box's percentage margins and padding resolve against the
/// container's width at the time, a replaced box's percentage height
/// against the heights above it.
fn ownWidthsPortable(b: *const Box) bool {
    const st = b.style;
    if (b.kind == .inline_box) {
        for ([2]usize{ 1, 3 }) |i| {
            switch (st.padding[i]) {
                .px => {},
                else => return false,
            }
            switch (st.margin[i]) {
                .px, .auto => {},
                else => return false,
            }
        }
    }
    if (b.node != null and b.kind != .text) {
        const pct = struct {
            fn la(v: style.LengthAuto) bool {
                return v == .percent or (v == .calc and v.calc.pct != 0);
            }
        };
        if (pct.la(st.height)) return false;
        switch (st.max_height) {
            .percent => return false,
            .calc => |m| if (m.pct != 0) return false,
            else => {},
        }
    }
    return true;
}

/// A box's identity among its siblings, for pairing children when their
/// count changed: its element, or a generated box's place, or an
/// anonymous box's first child's.
fn identOf(l: *const Layout, id: BoxId, first: bool) u64 {
    const b = l.get(id);
    if (b.generated) return (1 << 40) | @as(u64, @intFromBool(first));
    if (b.node) |nd| return @as(u64, nd) << 1;
    if (b.children.items.len > 0) return identOf(l, b.children.items[0], true);
    return 1 << 41;
}

/// Match this layout's boxes with the layout before's (`Same`).
fn matchPrev(l: *Layout, p: *const Layout) Error!void {
    const n = l.boxes.len;
    l.prev = p;
    l.match = try l.a.alloc(BoxId, n);
    @memset(l.match, no_entry);
    l.same = try l.a.alloc(Same, n);
    @memset(l.same, .{});
    l.sizes = try l.a.alloc(u32, n);
    const mark = l.scratch_fba.end_index;
    defer l.scratch_fba.end_index = mark;
    const memo = try sa(l).create(StyleMemo);
    memo.* = .{};
    pairBoxes(l, p, memo, l.root, p.root);
    if (l.same[l.root].subtree) l.inc.same_boxes = l.sizes[l.root];
}

fn pairBoxes(l: *Layout, p: *const Layout, memo: *StyleMemo, n: BoxId, o_in: ?BoxId) void {
    const nb = l.get(n);
    const nc = nb.children.items;
    var size: u32 = 1;
    var multi = hasColumns(nb);
    var same = false;
    var widths = false;
    if (o_in) |o| {
        l.match[n] = o;
        const ob = p.get(o);
        const oc = ob.children.items;
        const shallow = shallowSame(l, p, memo, n, o);
        var kids_same = nc.len == oc.len;
        var kids_widths = true;
        if (nc.len == oc.len) {
            for (nc, oc) |c, d| pairBoxes(l, p, memo, c, d);
        } else {
            // Children came or went: pair them by identity, in order.
            var j: usize = 0;
            for (nc, 0..) |c, ci| {
                const ident = identOf(l, c, ci == 0);
                var k = j;
                const end = @min(oc.len, j + 64);
                const found: ?usize = while (k < end) : (k += 1) {
                    if (identOf(p, oc[k], k == 0) == ident) break k;
                } else null;
                if (found) |f| {
                    pairBoxes(l, p, memo, c, oc[f]);
                    j = f + 1;
                } else pairBoxes(l, p, memo, c, null);
            }
        }
        for (nc) |c| {
            kids_same = kids_same and l.same[c].subtree;
            kids_widths = kids_widths and l.same[c].widths;
        }
        same = shallow and kids_same;
        widths = same and kids_widths and ownWidthsPortable(nb);
    } else for (nc) |c| pairBoxes(l, p, memo, c, null);
    for (nc) |c| {
        size += l.sizes[c];
        multi = multi or l.same[c].multicol;
        if (!same and l.same[c].subtree) l.inc.same_boxes += l.sizes[c];
    }
    l.sizes[n] = size;
    l.same[n] = .{ .subtree = same, .widths = widths, .multicol = multi };
}

// ------------------------------------------------- restyle without layout

/// The layout's boxes given the styles of `new` where `old` (the styles
/// they were laid out with) differs only in what paints
/// (`invalidate.paint_fields`): each box takes the style its element,
/// generated box or anonymous parent has in `new`, and no box moves.
/// False, the layout untouched, when a box's style cannot be said
/// without building the boxes again (a copy the layout made of an
/// element's style, an anonymous table part under a changed parent): the
/// caller lays out. What the caller must have checked: every change
/// from `old` to `new` paints only, and no node came or went.
pub fn restyleBoxes(l: *Layout, old: *const style.Styles, new: *const style.Styles) Error!bool {
    const n = l.boxes.len;
    const ns = try l.a.alloc(*const Computed, n);
    defer l.a.free(ns);
    // Boxes are reached parents first (by the tree, not by index: an
    // anonymous block is appended after the boxes it wraps).
    var stack: std.ArrayList(BoxId) = .empty;
    defer stack.deinit(l.a);
    ns[l.root] = l.get(l.root).style;
    try stack.append(l.a, l.root);
    var reached: std.ArrayList(BoxId) = .empty;
    defer reached.deinit(l.a);
    while (stack.pop()) |id| {
        for (l.get(id).children.items) |c| {
            ns[c] = (try newStyleOf(l, c, old, new, ns)) orelse return false;
            if (ns[c] != l.get(c).style) try reached.append(l.a, c);
            try stack.append(l.a, c);
        }
    }
    // A box no tree walk reaches (left behind by a relayout of its
    // subtree: nothing paints it, but a scan by index finds it) takes
    // its element's new style (a text run its parent element's), as a
    // layout from scratch would have given the copy it is.
    const seen = try l.a.alloc(bool, n);
    defer l.a.free(seen);
    @memset(seen, false);
    seen[l.root] = true;
    stack.clearRetainingCapacity();
    try stack.append(l.a, l.root);
    while (stack.pop()) |id| for (l.get(id).children.items) |c| {
        seen[c] = true;
        try stack.append(l.a, c);
    };
    for (seen, 0..) |s, i| if (!s) {
        const b = l.box(@intCast(i));
        var node = b.node orelse continue;
        if (b.kind == .text) node = l.doc.flatParent(node) orelse continue;
        if (node >= old.computed.len or node >= new.computed.len) continue;
        if (b.style == old.computed[node]) try reached.append(l.a, @intCast(i));
        ns[i] = new.computed[node];
    };
    for (reached.items) |c| l.box(c).style = ns[c];
    l.styles = new;
    return true;
}

/// The nearest ancestor of `id` with an element of its own.
fn elementAbove(l: *const Layout, id: BoxId) ?BoxId {
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const b = l.get(pid);
        if (b.node != null and b.kind != .text and !b.generated) return pid;
    }
    return null;
}

fn newStyleOf(l: *Layout, id: BoxId, old: *const style.Styles, new: *const style.Styles, ns: []*const Computed) Error!?*const Computed {
    const b = l.get(id);
    const was = b.style;
    const parent = b.parent orelse return was;
    switch (b.kind) {
        .text, .marker, .br => if (b.kind == .text or b.node == null) {
            // A run of text takes the style of the box it was built
            // under: an ancestor whose style it shares (anonymous blocks
            // may stand between).
            var p: ?BoxId = parent;
            while (p) |pid| : (p = l.get(pid).parent) if (l.get(pid).style == was) return ns[pid];
            return null;
        },
        else => {},
    }
    if (b.node) |node| {
        if (node >= old.computed.len or node >= new.computed.len) return null;
        if (was == old.computed[node]) return new.computed[node];
        // A copy the layout made (the root's or body's overflow given to
        // the viewport): kept while the element's style stands.
        if (old.computed[node] == new.computed[node]) return was;
        return null;
    }
    if (b.generated) {
        // A `::before`/`::after` box: its originating element is the
        // element box it was built under.
        const host_box = elementAbove(l, id) orelse return null;
        const origin = l.get(host_box).node.?;
        for ([_]style.PseudoElement{ .before, .after }) |pe| {
            if (old.pseudoOf(origin, pe) == was) return new.pseudoOf(origin, pe);
        }
        return null;
    }
    // Anonymous: its parent's inherited values.
    const ps_old = l.get(parent).style;
    const ps_new = ns[parent];
    if (ps_old == ps_new) return was;
    const plain = style.anonymous(ps_old);
    if (!style.computedEql(&plain, was)) return null;
    const st = try l.a.create(Computed);
    st.* = style.anonymous(ps_new);
    return st;
}

/// How far apart two positions may be and still be the same: a subtree
/// copied from the layout before is translated, and `(y + a) + d` is not
/// always `(y + d) + a` in floating point — the two differ in the last
/// bits (2e-14 px on the reftests). A millionth of a pixel is far below
/// anything that paints and far above any such difference.
pub const position_tolerance: f64 = 1e-6;

/// The largest difference `firstDifference` let pass as the same.
pub var stat_max_drift: f64 = 0;

fn nearF(a: f64, b: f64) bool {
    if (a == b) return true;
    const d = @abs(a - b);
    if (!(d <= position_tolerance)) return false;
    stat_max_drift = @max(stat_max_drift, d);
    return true;
}

/// Field by field, floats within `position_tolerance`.
fn near(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .float => return nearF(a, b),
        .optional => |o| {
            if (a == null) return b == null;
            if (b == null) return false;
            return near(o.child, a.?, b.?);
        },
        .array => |arr| {
            for (0..arr.len) |i| if (!near(arr.child, a[i], b[i])) return false;
            return true;
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| if (!near(f.type, @field(a, f.name), @field(b, f.name))) return false;
            return true;
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) return std.mem.eql(u8, a, b);
            return std.meta.eql(a, b);
        },
        else => return std.meta.eql(a, b),
    }
}

/// The first way two layouts of one document differ — a box's kind,
/// node, tree, geometry, lines or style, a fragment, the lists the
/// painter reads — said in a line, or null when they are the same box
/// for box (positions within `position_tolerance`). A check that an
/// incremental layout equals one made from scratch (`WEBSHOT_CHECKINC`).
pub fn firstDifference(x: *const Layout, y: *const Layout, buf: []u8) ?[]const u8 {
    if (x.boxes.len != y.boxes.len) return std.fmt.bufPrint(buf, "{d} boxes against {d}", .{ x.boxes.len, y.boxes.len }) catch "box counts differ";
    if (!nearF(x.height, y.height)) return std.fmt.bufPrint(buf, "height {d} against {d}", .{ x.height, y.height }) catch "heights differ";
    for (0..x.boxes.len) |i| {
        const a = x.get(@intCast(i));
        const b = y.get(@intCast(i));
        const what: ?[]const u8 = blk: {
            if (a.kind != b.kind) break :blk "kind";
            if (a.node != b.node) break :blk "node";
            if (a.parent != b.parent) break :blk "parent";
            if (!std.mem.eql(BoxId, a.children.items, b.children.items)) break :blk "children";
            if (!std.mem.eql(u8, a.text, b.text)) break :blk "text";
            if (!std.mem.eql(u8, a.marker_text, b.marker_text)) break :blk "marker";
            if (!nearF(a.x, b.x) or !nearF(a.y, b.y) or !nearF(a.w, b.w) or !nearF(a.h, b.h)) break :blk "geometry";
            if (!nearF(a.rel_dx, b.rel_dx) or !nearF(a.rel_dy, b.rel_dy)) break :blk "relative offset";
            if (!near([4]f64, a.margin, b.margin) or !near([4]f64, a.padding, b.padding) or !near([4]f64, a.border, b.border))
                return std.fmt.bufPrint(buf, "box {d} ({s}, node {?d}): edges differ: margin {any} padding {any} border {any} against {any} {any} {any}", .{ i, @tagName(a.kind), a.node, a.margin, a.padding, a.border, b.margin, b.padding, b.border }) catch "edges differ";
            if (a.lines.items.len != b.lines.items.len) break :blk "line count";
            // (An empty line's first fragment is wherever the list ended.)
            for (a.lines.items, b.lines.items, 0..) |la, lb, li| if (!near(Line, la, lb) and !(la.frag_count == 0 and lb.frag_count == 0 and near(Line, .{ .x = la.x, .y = la.y, .w = la.w, .h = la.h, .baseline = la.baseline, .first_frag = 0, .frag_count = 0 }, .{ .x = lb.x, .y = lb.y, .w = lb.w, .h = lb.h, .baseline = lb.baseline, .first_frag = 0, .frag_count = 0 })))
                return std.fmt.bufPrint(buf, "box {d} ({s}, node {?d}): line {d} differs: {any} against {any}", .{ i, @tagName(a.kind), a.node, li, la, lb }) catch "a line differs";
            if (a.generated != b.generated or a.split != b.split or a.item != b.item or a.multicol != b.multicol or a.col_split != b.col_split or a.laid_out != b.laid_out) break :blk "flags";
            if (!near(?f64, a.stretched_h, b.stretched_h)) break :blk "stretched height";
            if (!style.computedEql(a.style, b.style)) break :blk "style";
            break :blk null;
        };
        if (what) |w| return std.fmt.bufPrint(buf, "box {d} ({s}, node {?d}): {s} differs: at {d},{d} {d}x{d} against {d},{d} {d}x{d}; colour {d},{d},{d} against {d},{d},{d}", .{ i, @tagName(a.kind), a.node, w, a.x, a.y, a.w, a.h, b.x, b.y, b.w, b.h, a.style.color.r, a.style.color.g, a.style.color.b, b.style.color.r, b.style.color.g, b.style.color.b }) catch "a box differs";
    }
    if (x.fragments.len != y.fragments.len) return std.fmt.bufPrint(buf, "{d} fragments against {d}", .{ x.fragments.len, y.fragments.len }) catch "fragment counts differ";
    for (0..x.fragments.len) |i| {
        const a = x.fragments.get(i);
        const b = y.fragments.get(i);
        if (!near(Fragment, a.*, b.*))
            return std.fmt.bufPrint(buf, "fragment {d} (box {d}, \"{s}\") differs: at {d},{d} {d}x{d} against box {d} \"{s}\" at {d},{d} {d}x{d}", .{ i, a.box, a.text[0..@min(a.text.len, 24)], a.x, a.y, a.w, a.h, b.box, b.text[0..@min(b.text.len, 24)], b.x, b.y, b.w, b.h }) catch "a fragment differs";
    }
    if (x.absolutes.items.len != y.absolutes.items.len) return std.fmt.bufPrint(buf, "{d} absolutes against {d}", .{ x.absolutes.items.len, y.absolutes.items.len }) catch "the absolutes differ";
    for (x.absolutes.items, y.absolutes.items, 0..) |a, b, i| if (!near(Absolute, a, b))
        return std.fmt.bufPrint(buf, "absolute {d} differs: box {d} in {d}, static {any} against box {d} in {d}, static {any}", .{ i, a.box, a.cb, a.static, b.box, b.cb, b.static }) catch "an absolute differs";
    if (x.floats.items.len != y.floats.items.len) return std.fmt.bufPrint(buf, "{d} floats against {d}", .{ x.floats.items.len, y.floats.items.len }) catch "the floats differ";
    for (x.floats.items, y.floats.items, 0..) |a, b, i| if (!near(FloatRec, a, b))
        return std.fmt.bufPrint(buf, "float {d} differs: box {d} at {d},{d} {d}x{d} in {d} against box {d} at {d},{d} {d}x{d} in {d}", .{ i, a.box, a.x, a.y, a.w, a.h, a.bfc, b.box, b.x, b.y, b.w, b.h, b.bfc }) catch "a float differs";
    if (x.column_pieces.items.len != y.column_pieces.items.len or x.column_rows.items.len != y.column_rows.items.len) return "the column records differ";
    for (x.column_pieces.items, y.column_pieces.items) |a, b| if (!near(ColumnPiece, a, b)) return "a column piece differs";
    for (x.column_rows.items, y.column_rows.items) |a, b| if (!near(ColumnRow, a, b)) return "a column row differs";
    if (x.has_fixed != y.has_fixed or x.has_sticky != y.has_sticky) return std.fmt.bufPrint(buf, "fixed {} sticky {} against fixed {} sticky {}", .{ x.has_fixed, x.has_sticky, y.has_fixed, y.has_sticky }) catch "fixed or sticky differs";
    if (!std.meta.eql(x.viewport_overflow, y.viewport_overflow)) return "the viewport's overflow differs";
    return null;
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");

fn layoutText(a: std.mem.Allocator, src: []const u8, w: f64) !*Layout {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = w, .height = 300 };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: FixedFonts = .{};
    return layoutDocument(a, doc, styles, fixed.fonts(), w, 300);
}

fn boxOf(l: *const Layout, doc: *const dom.Document, sel_text: []const u8) *const Box {
    const selectors = @import("selectors.zig");
    const sel = selectors.Selector.parse(l.a, sel_text) catch unreachable;
    const id = sel.queryFirst(doc, dom.document_id).?;
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == id) return l.boxes.get(i);
    unreachable;
}

// A stray fragment of a site's text at the window's foot (2026-12-19): a
// bottom bar at `bottom: 0` moved off the screen by `translateY(100%)`
// was put back at the foot after its translation; the `translate`
// property was not read; the visually hidden patterns `clip: rect(…)`,
// `content-visibility: hidden` and a closed `[popover]` were drawn.
test "layout: what a page hides at the foot stays hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div id=a style='position:fixed;bottom:0;height:30px;transform:translateY(100%)'>x</div><div id=b style='position:fixed;bottom:40px;height:30px;translate:0 100%'>x</div><div id=c style='position:absolute;top:10px;height:30px;translate:5px 20px'>x</div><div id=cv style='content-visibility:hidden'><p>gone</p></div><div id=pop popover>x</div><dialog id=dl>x</dialog><span id=sr style='position:absolute;clip:rect(1px, 1px, 1px, 1px)'>x</span>", 400);
    const doc = l.doc;
    // The viewport is 300 tall (layoutText's).
    const vh = l.viewport_h;
    try std.testing.expectEqual(vh, boxOf(l, doc, "#a").y);
    try std.testing.expectEqual(vh - 40, boxOf(l, doc, "#b").y);
    try std.testing.expectEqual(@as(f64, 30), boxOf(l, doc, "#c").y);
    try std.testing.expectEqual(@as(f64, 5), boxOf(l, doc, "#c").x);
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#cv").h);
    try std.testing.expect(!hasBox(l, doc, "#pop"));
    try std.testing.expect(!hasBox(l, doc, "#dl"));
    // `clip: rect(1px, 1px, 1px, 1px)` is an inset that leaves nothing.
    const clip = boxOf(l, doc, "#sr").style.clip_path;
    try std.testing.expect(clip == .inset);
    try std.testing.expectEqual(@as(f64, 1), clip.inset.top.px);
    try std.testing.expectEqual(@as(f64, -1), clip.inset.right.calc.px);
    try std.testing.expectEqual(@as(f64, 100), clip.inset.bottom.calc.pct);
}

fn hasBox(l: *const Layout, doc: *const dom.Document, sel_text: []const u8) bool {
    const selectors = @import("selectors.zig");
    const sel = selectors.Selector.parse(l.a, sel_text) catch unreachable;
    const id = sel.queryFirst(doc, dom.document_id).?;
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == id) return true;
    return false;
}

// A site's accordion (2026-12-19): a grid whose one row is `0fr` while
// closed and `1fr` open, over an `overflow: hidden` body. The row took
// the body's min-content height and the body was not stretched below
// its content, so a closed item showed its body.
test "layout: a 0fr grid row over an overflow-hidden body is closed, a 1fr one is the body's height" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div id=c style='display:grid;grid-template-rows:0fr'><div id=cb style='overflow:hidden;min-height:0'>one<br>two</div></div><div id=o style='display:grid;grid-template-rows:1fr'><div id=ob style='overflow:hidden'>one<br>two</div></div><div id=v style='display:grid;grid-template-rows:0fr'><div id=vb>one<br>two</div></div>", 400);
    const doc = l.doc;
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#c").h);
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#cb").h);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, doc, "#o").h);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, doc, "#ob").h);
    // Not a scroll container: its content is its minimum.
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, doc, "#v").h);
}

test "layout: blocks stack, margins collapse, widths fill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><div id=a style='height:10px;margin:20px 0'></div><div id=b style='height:10px;margin:30px 0;width:50%'></div><p style='margin:0'>x</p>", 400);
    const doc = l.doc;
    const ba = boxOf(l, doc, "#a");
    const bb = boxOf(l, doc, "#b");
    try std.testing.expectEqual(@as(f64, 20), ba.y);
    try std.testing.expectEqual(@as(f64, 400), ba.w);
    // 20 + 10, then the larger of 20 and 30.
    try std.testing.expectEqual(@as(f64, 60), bb.y);
    try std.testing.expectEqual(@as(f64, 200), bb.w);
    const bp = boxOf(l, doc, "p");
    try std.testing.expectEqual(@as(f64, 100), bp.y);
    try std.testing.expectEqual(@as(usize, 1), bp.lines.items.len);
}

test "layout: white space the tree leaves out builds no box, and lists are as long as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Between blocks, before the first block, in a flex and a grid
    // container: no box. Between inlines: a box, as it shows.
    const l = try layoutText(a, "<body>\n <div>\n <p>a</p>\n <p>b</p>\n </div>\n <div style='display:flex'> <i>c</i> <i>d</i> </div>\n <div style='display:grid'> <b>e</b> </div>\n <div><i>f</i> <i>g</i></div>\n <pre> </pre>\n</body>", 400);
    const m = memCensus(l);
    var blank_reached: usize = 0;
    for (0..l.boxes.len) |i| {
        const b = l.get(@intCast(i));
        if (b.kind == .text and isBlank(b.text) and b.style.white_space != .pre) blank_reached += 1;
        // A list made at the box's close holds what it was given, no more.
        if (b.children.items.len > 0) try std.testing.expect(b.children.capacity == b.children.items.len);
        if (b.lines.items.len > 0) try std.testing.expect(b.lines.capacity == b.lines.items.len);
    }
    // The body's and the outer div's first children are white space
    // before a block: none either. The space between f and g shows.
    try std.testing.expectEqual(@as(usize, 0), m.unreachable_boxes);
    try std.testing.expectEqual(@as(usize, 1), blank_reached);
    // What lays out is unchanged: the paragraphs stack, the flex items sit
    // side by side with no item between them.
    const doc = l.doc;
    const pa = boxOf(l, doc, "p");
    try std.testing.expectEqual(@as(usize, 1), pa.lines.items.len);
    const flex = l.get(boxOf(l, doc, "i").parent.?);
    try std.testing.expectEqual(@as(usize, 2), flex.children.items.len);
}

test "layout: lines wrap, floats intrude, inline-block sits on the baseline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 16px font: 8px per cell; "aaaa bbbb cccc" is 14 cells = 112px.
    const l = try layoutText(a, "<body style='margin:0;font-size:16px;line-height:20px'><p style='margin:0;width:80px'>aaaa bbbb cccc</p><div id=f style='float:left;width:50px;height:50px'></div><p id=q style='margin:0'>zz</p>", 400);
    const doc = l.doc;
    const bp = boxOf(l, doc, "p");
    try std.testing.expectEqual(@as(usize, 2), bp.lines.items.len);
    try std.testing.expectEqual(@as(f64, 40), bp.h);
    const f = boxOf(l, doc, "#f");
    try std.testing.expectEqual(@as(f64, 40), f.y);
    const q = boxOf(l, doc, "#q");
    try std.testing.expectEqual(@as(f64, 40), q.y);
    // The line starts right of the float.
    try std.testing.expectEqual(@as(f64, 50), q.lines.items[0].x);
}

// ------------------------------------------------------------ hit testing

/// The element under document point (x, y): the deepest box whose
/// border box holds the point, text counting for its parent element;
/// null over the canvas alone. A host's click or hover starts here and
/// walks the DOM up to what it wants (a link, a control).
// ------------------------------------------------- scrolling and sticky

/// A box whose vertical overflow scrolls (`scroll` or `auto`), the root
/// aside (the viewport scrolls the root).
pub fn isScrollContainer(b: *const Box) bool {
    return b.kind != .root and b.kind != .text and (b.style.overflow_y == .scroll or b.style.overflow_y == .auto);
}

/// A box that clips its content (any non-visible overflow, or `contain:
/// paint`).
pub fn clipsOverflow(b: *const Box) bool {
    return b.kind != .root and b.kind != .text and (b.style.overflow_x != .visible or b.style.overflow_y != .visible or b.style.contain_paint);
}

/// Which axes a box clips its content on, across and down: `clip` on
/// one axis leaves the other visible, any other non-visible value makes
/// both clip (CSS Overflow 3 §3.1); `contain: paint` clips both, at the
/// overflow clip edge as `clip` does (CSS Containment 2 §3.3).
pub fn clipAxes(st: *const style.Computed) [2]bool {
    if (st.contain_paint) return .{ true, true };
    const ox = st.overflow_x;
    const oy = st.overflow_y;
    return .{ ox != .visible or (oy != .visible and oy != .clip), oy != .visible or (ox != .visible and ox != .clip) };
}

/// Whether a box's clip is at its overflow clip edge (`overflow: clip`
/// or `contain: paint`: `overflow-clip-margin` applies), not at its
/// padding box.
pub fn clipsAtEdge(st: *const style.Computed) bool {
    return st.overflow_x == .clip or st.overflow_y == .clip or st.contain_paint;
}

/// The scrollable overflow of a container: how far its content reaches
/// below its padding box's top, from every descendant box (floats and
/// positioned ones included, a fixed one not).
pub fn scrollExtent(l: *const Layout, id: BoxId) f64 {
    const b = l.get(id);
    const top = b.y + b.border[0];
    var bottom = top + b.h - b.border[0] - b.border[2];
    var stack: [64]BoxId = undefined;
    var n: usize = 0;
    for (b.children.items) |c| if (n < stack.len) {
        stack[n] = c;
        n += 1;
    };
    while (n > 0) {
        n -= 1;
        const cid = stack[n];
        const cb = l.get(cid);
        if (cb.kind == .text or cb.style.position == .fixed) continue;
        if (cb.laid_out) bottom = @max(bottom, cb.y + cb.h + cb.margin[2]);
        for (cb.children.items) |c| if (n < stack.len) {
            stack[n] = c;
            n += 1;
        };
    }
    return bottom - top;
}

/// How far a container can scroll: its extent past its padding box.
/// Less than half a pixel is the arithmetic's, not the page's: summed
/// fractional heights came 1e-14 past Wikipedia's Appearance panel
/// (`overflow-y: auto`), whose thumb then filled its whole height, a
/// grey bar beside it (2026-12-15).
pub fn scrollMax(l: *const Layout, id: BoxId) f64 {
    const b = l.get(id);
    const inner = b.h - b.border[0] - b.border[2];
    const over = scrollExtent(l, id) - inner;
    return if (over < 0.5) 0 else over;
}

/// A box the painter renders as a layer of its own (a stacking
/// context): translucent, transformed beyond a translation, clipped by
/// a shape, or filtered (its own pixels, or the backdrop behind it).
pub fn isLayerBox(b: *const Box) bool {
    if (b.kind == .root or b.kind == .text) return false;
    const st = b.style;
    return (st.opacity > 0 and st.opacity < 1) or st.transform_fns.len > 0 or st.clip_path != .none or st.filter.len > 0 or st.backdrop_filter.len > 0;
}

/// The nearest ancestor that owns an absolutely positioned box's
/// painting: a layer box above it (a stacking context takes every
/// descendant), or the nearest overflow box that clips it — and a box
/// clips an out-of-flow descendant when the descendant's containing
/// block is that box or inside it (CSS 2.1 §11.1.1, CSS Overflow 3
/// §3): an overflow box between the descendant and its containing
/// block does not clip it, one above the containing block does (its
/// containing block's own chain is followed the same way). Null when a
/// stacking context (a positioned box or flex item with a z-index)
/// comes first — that context paints it, inside whatever clips the
/// context — or when nothing clips it (a fixed box: the viewport).
///
/// Until 2026-12-18 only the boxes between it and its containing
/// block clipped, which is the rule upside down: Reddit's gallery
/// backdrop (absolute in a relative slide, the slide in an `overflow:
/// hidden` list) was painted over the whole page, enlarged.
pub fn clipAncestor(l: *const Layout, id: BoxId) ?BoxId {
    return clipWalk(l, id, true);
}

/// The nearest overflow box that clips an out-of-flow box, by the rule
/// above (layers and stacking contexts aside): what it paints outside
/// that box is not seen, and does not make the document taller.
pub fn overflowClipper(l: *const Layout, id: BoxId) ?BoxId {
    return clipWalk(l, id, false);
}

fn clipWalk(l: *const Layout, id: BoxId, painting: bool) ?BoxId {
    // The containing block still to reach (null: in flow from here up,
    // every clip applies).
    var cb: ?BoxId = containingBlockFor(l, id);
    if (cb.? == l.root) return if (painting) layerAbove(l, id) else null;
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.kind == .root) return null;
        if (painting and isLayerBox(pb)) return pid;
        const at_cb = cb != null and cb.? == pid;
        if (cb == null or at_cb) {
            if (clipsOverflow(pb)) return pid;
            if (painting and isStackingContext(l, pid)) return null;
        }
        if (at_cb or cb == null) {
            // Out of flow itself: escape again, to its own block.
            cb = if (pb.style.position == .absolute or pb.style.position == .fixed) containingBlockFor(l, pid) else null;
            if (cb != null and cb.? == l.root) return if (painting) layerAbove(l, pid) else null;
        }
    }
    return null;
}

/// The nearest layer box above `id`, for a box no clip holds.
fn layerAbove(l: *const Layout, id: BoxId) ?BoxId {
    var p = l.get(id).parent;
    while (p) |pid| : (p = l.get(pid).parent) if (isLayerBox(l.get(pid))) return pid;
    return null;
}

/// Whether a box is a stacking context the painter keeps (CSS 2.1
/// Appendix E, CSS Flexbox 1 §4.3, CSS Grid 1 §9.5): a positioned box
/// with a z-index, a flex or grid item with one (whatever its
/// position), or a layer box.
pub fn isStackingContext(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind == .root or b.kind == .text) return false;
    if (isLayerBox(b)) return true;
    if (b.style.z_index == null) return false;
    return b.style.position != .static or isZItem(l, id);
}

/// A flex or grid item whose z-index applies though it is not
/// positioned (CSS Flexbox 1 §4.3): it paints as a positioned box
/// would, in its stacking context's layer.
pub fn isZItem(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.style.z_index == null or b.style.position != .static or b.isOutOfFlow() or b.isFloat()) return false;
    var p = b.parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (pb.kind == .anon_block) continue;
        return switch (pb.style.display) {
            .flex, .inline_flex, .grid, .inline_grid => true,
            else => false,
        };
    }
    return false;
}

pub const Bounds = struct { x: f64, y: f64, w: f64, h: f64 };

/// What a box's subtree paints: the union of its and its descendants'
/// border boxes (a fixed descendant aside), document coordinates.
pub fn paintBounds(l: *const Layout, id: BoxId) Bounds {
    const b = l.get(id);
    var x0 = b.x;
    var y0 = b.y;
    var x1 = b.x + b.w;
    var y1 = b.y + b.h;
    var stack: [64]BoxId = undefined;
    var n: usize = 0;
    for (b.children.items) |c| if (n < stack.len) {
        stack[n] = c;
        n += 1;
    };
    while (n > 0) {
        n -= 1;
        const cid = stack[n];
        const cb = l.get(cid);
        if (cb.kind == .text or cb.style.position == .fixed) continue;
        if (cb.laid_out and cb.kind != .inline_box) {
            x0 = @min(x0, cb.x);
            y0 = @min(y0, cb.y);
            x1 = @max(x1, cb.x + cb.w);
            y1 = @max(y1, cb.y + cb.h);
        }
        for (cb.lines.items) |ln| {
            x0 = @min(x0, ln.x);
            y0 = @min(y0, ln.y);
            x1 = @max(x1, ln.x + ln.w);
            y1 = @max(y1, ln.y + ln.h);
        }
        for (cb.children.items) |c| if (n < stack.len) {
            stack[n] = c;
            n += 1;
        };
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// A sticky box's offset at this scroll: it is held at its `top` (or
/// `bottom`) inset of the scrollport — the viewport, or the nearest
/// scroll container — while its containing block's content box has room
/// for it (CSS Positioned Layout §3.4).
pub fn stickyOffset(l: *const Layout, id: BoxId, scroll_y: f64) f64 {
    const b = l.get(id);
    if (b.style.position != .sticky) return 0;
    // The scrollport, in the coordinates the box was laid out in.
    var view_top = scroll_y;
    var view_bottom = scroll_y + l.viewport_h;
    var p = b.parent;
    while (p) |pid| : (p = l.get(pid).parent) {
        const pb = l.get(pid);
        if (isScrollContainer(pb)) {
            view_top = pb.y + pb.border[0] + pb.scroll_top;
            view_bottom = view_top + pb.h - pb.border[0] - pb.border[2];
            break;
        }
    }
    const parent = l.get(b.parent orelse return 0);
    const cb_top = parent.contentY();
    const cb_bottom = parent.contentY() + parent.contentH();
    const outer_top = b.y - b.margin[0];
    const outer_bottom = b.y + b.h + b.margin[2];
    var dy: f64 = 0;
    if (resolveLA(b.style.inset[0], l.viewport_h)) |t| {
        dy = @max(0, view_top + t - outer_top);
        dy = @min(dy, @max(0, cb_bottom - outer_bottom));
    }
    if (resolveLA(b.style.inset[2], l.viewport_h)) |bt| {
        var up = @min(0, view_bottom - bt - outer_bottom);
        up = @max(up, @min(0, cb_top - outer_top));
        if (dy == 0) dy = up;
    }
    return dy;
}

/// How far the painter moves a box from where the flow put it, at this
/// scroll: the sticky offsets of the box and its ancestors, less the
/// scroll of every container above it.
pub fn flowOffset(l: *const Layout, id: BoxId, scroll_y: f64) f64 {
    if (!l.has_sticky and !l.has_scrolled) return 0;
    var off: f64 = 0;
    var cur: ?BoxId = id;
    var first = true;
    while (cur) |c| : (cur = l.get(c).parent) {
        const b = l.get(c);
        if (b.style.position == .sticky) off += stickyOffset(l, c, scroll_y);
        // Any box a host scrolled (an `overflow: hidden` one may be, by
        // a script: it is a scroll container, CSS Overflow 3 §3).
        if (!first) off -= b.scroll_top;
        first = false;
    }
    return off;
}

/// How far a box is moved across by the horizontal scroll offsets of the
/// boxes above it (CSS Overflow 3 §2.3).
pub fn flowOffsetX(l: *const Layout, id: BoxId) f64 {
    if (!l.has_scrolled) return 0;
    var off: f64 = 0;
    var cur = l.get(id).parent;
    while (cur) |c| : (cur = l.get(c).parent) off -= l.get(c).scroll_left;
    return off;
}

/// Whether a box may be scrolled on an axis (0 across, 1 down) — by a
/// script, or by the user when `user`: it clips its overflow on that
/// axis with `hidden` (scripts only), `scroll` or `auto` (CSS Overflow 3
/// §3: `clip` makes no scroll container).
pub fn scrollsOn(b: *const Box, axis: u1, user: bool) bool {
    if (b.kind == .root or b.kind == .text) return false;
    const o = if (axis == 0) b.style.overflow_x else b.style.overflow_y;
    return switch (o) {
        .scroll, .auto => true,
        .hidden => !user,
        else => false,
    };
}

/// The scrollable overflow across: how far the content reaches right of
/// the padding box's left edge (descendants, floats and positioned ones
/// included, a fixed one not).
pub fn scrollExtentX(l: *const Layout, id: BoxId) f64 {
    const b = l.get(id);
    const left = b.x + b.border[3];
    var right = left + b.w - b.border[1] - b.border[3];
    var stack: [256]BoxId = undefined;
    var n: usize = 0;
    for (b.children.items) |c| if (n < stack.len) {
        stack[n] = c;
        n += 1;
    };
    while (n > 0) {
        n -= 1;
        const cid = stack[n];
        const cb = l.get(cid);
        if (cb.kind == .text or cb.style.position == .fixed) continue;
        if (cb.laid_out and cb.kind != .inline_box) right = @max(right, cb.x + cb.w + cb.margin[1]);
        for (cb.lines.items) |ln| right = @max(right, ln.x + ln.w);
        if (clipsOverflow(cb)) continue;
        for (cb.children.items) |c| if (n < stack.len) {
            stack[n] = c;
            n += 1;
        };
    }
    return right - left + b.padding[1];
}

/// How far a box can scroll across.
pub fn scrollMaxX(l: *const Layout, id: BoxId) f64 {
    const b = l.get(id);
    const inner = b.w - b.border[1] - b.border[3];
    const over = scrollExtentX(l, id) - inner;
    return if (over < 0.5) 0 else over;
}

/// Where a scroll container's offset on an axis (0 across, 1 down)
/// comes to rest when asked to go to `want` (CSS Scroll Snap 1): with
/// `scroll-snap-type` on that axis, at the snap position of one of its
/// descendants' `scroll-snap-align` (start, end or centre of the
/// snapport, the padding box), clamped to what it can scroll. `dir`
/// is the direction the scroll went (a wheel step, a button): the
/// nearest position past the start in that direction is taken, so a
/// step to the next slide is never snapped back; 0 takes the nearest
/// to `want` (a programmatic scroll). `mandatory` always snaps;
/// `proximity` only within a third of the snapport. `want` itself when
/// nothing applies.
pub fn snapScroll(l: *const Layout, id: BoxId, axis: u1, from: f64, want: f64, dir: f64) f64 {
    const b = l.get(id);
    const st = b.style;
    const on = switch (st.scroll_snap_axis) {
        .none => false,
        .x, .@"inline" => axis == 0,
        .y, .block => axis == 1,
        .both => true,
    };
    if (!on) return want;
    const max = if (axis == 0) scrollMaxX(l, id) else scrollMax(l, id);
    const port0 = if (axis == 0) b.x + b.border[3] else b.y + b.border[0];
    const port = if (axis == 0) b.w - b.border[1] - b.border[3] else b.h - b.border[0] - b.border[2];
    var best: ?f64 = null;
    var best_d: f64 = std.math.inf(f64);
    var stack: [256]BoxId = undefined;
    var n: usize = 0;
    for (b.children.items) |c| if (n < stack.len) {
        stack[n] = c;
        n += 1;
    };
    while (n > 0) {
        n -= 1;
        const cid = stack[n];
        const cb = l.get(cid);
        if (cb.kind == .text) continue;
        const al = cb.style.scroll_snap_align[if (axis == 0) 1 else 0];
        if (al != .none and cb.laid_out) {
            const s0 = if (axis == 0) cb.x else cb.y;
            const sz = if (axis == 0) cb.w else cb.h;
            const pos = std.math.clamp(switch (al) {
                .start => s0 - port0,
                .end => s0 + sz - port0 - port,
                .center => s0 + sz / 2 - port0 - port / 2,
                .none => unreachable,
            }, 0, max);
            const ok = if (dir > 0) pos > from + 0.5 else if (dir < 0) pos < from - 0.5 else true;
            const d = @abs(pos - want);
            if (ok and d < best_d) {
                best = pos;
                best_d = d;
            }
        }
        // A nested scroll container snaps its own content.
        if (cid != id and clipsOverflow(cb)) continue;
        for (cb.children.items) |c| if (n < stack.len) {
            stack[n] = c;
            n += 1;
        };
    }
    const pos = best orelse return want;
    if (!st.scroll_snap_strict and @abs(pos - want) > port / 3) return want;
    return pos;
}

/// Whether a box is inside a `position: fixed` subtree: laid out in
/// viewport coordinates, painted without the scroll.
pub fn inFixed(l: *const Layout, id: BoxId) bool {
    if (!l.has_fixed) return false;
    var cur: ?BoxId = id;
    while (cur) |c| : (cur = l.get(c).parent) {
        // A fixed box whose containing block is a transformed or
        // filtered ancestor scrolls with that ancestor.
        if (l.get(c).style.position == .fixed and containingBlockFor(l, c) == l.root) return true;
    }
    return false;
}

/// The element under a point: `x`, `y` in document coordinates (the
/// viewport's plus the scroll); a fixed subtree is tested against the
/// viewport's.
pub fn hitTest(l: *const Layout, x: f64, y: f64, scroll_y: f64) ?NodeId {
    return hitTestScrolled(l, x, y, 0, scroll_y);
}

/// `hitTest` for a viewport scrolled across too (a frame's: its
/// `scroll_x`): `x` is the viewport's plus `scroll_x`, and a fixed subtree
/// is tested against the viewport's on both axes.
pub fn hitTestScrolled(l: *const Layout, x: f64, y: f64, scroll_x: f64, scroll_y: f64) ?NodeId {
    var best: ?BoxId = null;
    var best_depth: usize = 0;
    // Inline content is where its fragments landed: one pass over them
    // finds every inline box under the point (a pass per box scanned the
    // whole list per box — 10⁸ compares a mouse move on a long article).
    var i: usize = 0;
    while (i < l.fragments.len) {
        const run = l.fragments.slice(i);
        i += run.len;
        for (run) |*f| {
            if (f.dead) continue;
            const xx = x - (if (scroll_x != 0 and inFixed(l, f.box)) scroll_x else 0) - flowOffsetX(l, f.box);
            if (!(xx >= f.x and xx < f.x + f.w)) continue;
            const yy = (if (inFixed(l, f.box)) y - scroll_y else y) - flowOffset(l, f.box, scroll_y);
            if (!(yy >= f.y and yy < f.y + f.h)) continue;
            if (!hittable(l, f.box, x, y, scroll_x, scroll_y)) continue;
            const depth = boxDepth(l, f.box);
            if (best == null or depth >= best_depth) {
                best = f.box;
                best_depth = depth;
            }
        }
    }
    var bi: usize = 0;
    while (bi < l.boxes.len) {
        const run = l.boxes.slice(bi);
        const base = bi;
        bi += run.len;
        for (run, 0..) |*b, k| {
            if (b.kind == .root or b.kind == .text or b.kind == .inline_box) continue;
            const id: BoxId = @intCast(base + k);
            const xx = x - (if (scroll_x != 0 and inFixed(l, id)) scroll_x else 0) - flowOffsetX(l, id);
            if (!(b.laid_out and xx >= b.x and xx < b.x + b.w)) continue;
            const yy = (if (inFixed(l, id)) y - scroll_y else y) - flowOffset(l, id, scroll_y);
            if (!(yy >= b.y and yy < b.y + b.h)) continue;
            // A box broken across columns is where its fragments are, not
            // the gaps of the union around them.
            if (b.col_split and !inColumnPieces(l, id, xx, yy)) continue;
            if (!hittable(l, id, x, y, scroll_x, scroll_y)) continue;
            const depth = boxDepth(l, id);
            if (best == null or depth >= best_depth) {
                best = id;
                best_depth = depth;
            }
        }
    }
    const id = best orelse return null;
    var b = l.get(id);
    while (b.node == null or l.doc.get(b.node.?).kind != .element) {
        const p = b.parent orelse return null;
        b = l.get(p);
    }
    return b.node;
}

/// Whether the pointer can hit a box at a point already inside it: not
/// when it is invisible (`visibility: hidden` takes it from hit testing
/// as from painting — CSS 2.1 §11.2, and its text with it), nor where an
/// ancestor that clips its overflow hides it (CSS Overflow 3 §3: the
/// clipped part is not there to hit). An absolutely positioned box
/// escapes the clips between it and its containing block, a fixed one
/// every clip; the painter clips the same way.
fn hittable(l: *const Layout, id: BoxId, x: f64, y: f64, scroll_x: f64, scroll_y: f64) bool {
    const b0 = l.get(id);
    if (b0.style.visibility != .visible) return false;
    // Above an absolute box, only a positioned ancestor clips it, and
    // that one ends the escape (it is the containing block).
    var escaping = b0.style.position == .absolute;
    if (b0.style.position == .fixed) return true;
    var cur = b0.parent;
    while (cur) |c| : (cur = l.get(c).parent) {
        const a = l.get(c);
        if (escaping) {
            if (a.style.position == .static) continue;
            escaping = false;
        }
        if (clipsOverflow(a)) {
            const axes = clipAxes(a.style);
            const clip_x = axes[0];
            const clip_y = axes[1];
            const yy = (if (inFixed(l, c)) y - scroll_y else y) - flowOffset(l, c, scroll_y);
            const xx = x - (if (scroll_x != 0 and inFixed(l, c)) scroll_x else 0) - flowOffsetX(l, c);
            const x0 = a.x + a.border[3];
            const y0 = a.y + a.border[0];
            if (clip_x and !(xx >= x0 and xx < x0 + a.w - a.border[1] - a.border[3])) return false;
            if (clip_y and !(yy >= y0 and yy < y0 + a.h - a.border[0] - a.border[2])) return false;
        }
        if (a.style.position == .absolute) escaping = true;
        if (a.style.position == .fixed) return true;
    }
    return true;
}

fn boxDepth(l: *const Layout, id: BoxId) usize {
    var d: usize = 0;
    var b = l.get(id);
    while (b.parent) |p| : (b = l.get(p)) d += 1;
    return d;
}

test "layout: hit test finds the link under a point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.parse(a, "<body style='margin:0;font-size:16px;line-height:20px'><div style='height:40px'></div><p style='margin:0'>go <a href='x.html'>there</a> now</p>", .{});
    const env: style.Env = .{ .width = 320, .height = 240 };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: FixedFonts = .{};
    const l = try layoutDocument(a, doc, styles, fixed.fonts(), 320, 240);
    // "go " is 3 cells of 8px; the link starts at x=24 on the line at y=40.
    const hit = hitTest(l, 30, 50, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(hit, "a"));
    const before = hitTest(l, 5, 50, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(before, "p"));
    const above = hitTest(l, 5, 10, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(above, "div"));
}

// Wikipedia's portal on the board (2026-12-15): the language list the
// "Read Wikipedia in your language" button opens is `visibility: hidden`
// in a `max-height: 0; overflow: hidden` box; its links, deeper than the
// button, took the pointer over the button's lower half (so the click
// never reached it) and over the app block below.
test "layout: hit testing skips what visibility hides and overflow clips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0;font-size:16px;line-height:20px'><p id=t style='margin:0;height:20px'>under</p><div style='height:0;overflow:hidden'><a href=x style='display:block;height:40px'>clipped</a></div><p id=u style='margin:0;height:20px'>below</p><div style='visibility:hidden;margin-top:-20px'><a href=y style='display:block;height:20px'>hidden</a><b id=v style='visibility:visible'>v</b></div><div style='position:relative;height:0;overflow:hidden'><div style='height:0'><a href=z style='position:absolute;top:0;left:0;height:40px;width:40px'>abs</a></div></div><div style='height:0;overflow:hidden'><div style='height:0'><a href=w style='position:absolute;top:100px;left:0;height:40px;width:40px'>out</a></div></div>", 400);
    const doc = l.doc;
    // The clipped link and the hidden one lie over the second paragraph.
    const hit = hitTest(l, 5, 30, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(hit, "p"));
    try std.testing.expectEqualStrings("u", doc.getAttr(hit, "id").?);
    // A visible child of a hidden box is hit.
    const vis = hitTest(l, 2, 50, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(vis, "b"));
    // Below the clipping box: nothing of the link that overflows it.
    if (hitTest(l, 5, 75, 0)) |below| try std.testing.expect(!doc.isHtml(below, "a"));
    // An absolute box escapes a clip between it and its containing block
    // (the initial one, here) but not its positioned container's.
    const out = hitTest(l, 5, 110, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(out, "a"));
}

// Wikipedia's portal footer (2026-12-15): two `float: left; clear: left;
// width: 35%` sidebars and an `inline-block` nav 65% wide. The second
// float ignored its `clear`, sat beside the first, and pushed the nav
// to start at 70% and run off the page.
test "layout: a float's clear puts it below the earlier floats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='width:400px'><div id=a style='float:left;clear:left;width:35%;height:50px'></div><div id=b style='float:left;clear:left;width:35%;height:30px;margin-top:5px'></div><nav id=n style='display:inline-block;width:65%;height:10px'></nav><div id=r style='float:right;width:10px;height:5px'></div><div id=c style='float:right;clear:both;width:10px;height:5px'></div></div>", 400);
    const doc = l.doc;
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#b").x);
    try std.testing.expectEqual(@as(f64, 55), boxOf(l, doc, "#b").y);
    // The nav beside them, on the first line.
    try std.testing.expectEqual(@as(f64, 140), boxOf(l, doc, "#n").x);
    try std.testing.expect(boxOf(l, doc, "#n").y < 20);
    // `clear: both` clears the left floats as well.
    try std.testing.expectEqual(@as(f64, 85), boxOf(l, doc, "#c").y);
}

// ------------------------------------------------- multi-column layout

fn expectNear(want: f64, got: f64) !void {
    try std.testing.expectApproxEqAbs(want, got, 0.01);
}

const h20 = "<div style='height:20px'></div>";

// Wikipedia's portal (2026-12-15): the language list is a `ul` with
// `column-width: 11.2rem`; with no multicol layout it was one column
// 9,000 px long.
test "layout: multicol: the used count and width from column-count, column-width or both" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'>" ++
        "<div id=m1 style='column-count:3;column-gap:20px'><div id=c1 style='height:20px'></div><div style='height:20px'></div><div id=c3 style='height:20px'></div><div style='height:20px'></div><div id=c5 style='height:20px'></div><div style='height:20px'></div></div>" ++
        "<div id=m2 style='-webkit-column-width:100px;column-gap:20px'>" ++ h20 ++ h20 ++ h20 ++ "<div id=d4 style='height:20px'></div>" ++ h20 ++ h20 ++ "</div>" ++
        "<div id=m3 style='columns:2 50px;column-gap:20px'>" ++ h20 ++ h20 ++ h20 ++ "<div id=e4 style='height:20px'></div>" ++ h20 ++ h20 ++ "</div>", 320);
    const doc = l.doc;
    // Three columns of (320 - 2×20) / 3, two items each.
    try expectNear(93.333, boxOf(l, doc, "#c1").w);
    try expectNear(113.333, boxOf(l, doc, "#c3").x);
    try expectNear(0, boxOf(l, doc, "#c3").y);
    try expectNear(226.667, boxOf(l, doc, "#c5").x);
    try expectNear(40, boxOf(l, doc, "#m1").h);
    // `column-width: 100px` fits two columns of 150 (the width is a
    // minimum); `columns: 2 50px` would fit four, the count caps it.
    try expectNear(170, boxOf(l, doc, "#d4").x);
    try expectNear(40, boxOf(l, doc, "#d4").y);
    try expectNear(60, boxOf(l, doc, "#m2").h);
    try expectNear(170, boxOf(l, doc, "#e4").x);
    try expectNear(100, boxOf(l, doc, "#e4").y);
    try expectNear(150, boxOf(l, doc, "#e4").w);
}

test "layout: multicol: gap normal is 1em, and the rule's row records the columns with content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px'><div id=m style='column-count:3;column-rule:4px solid red'>" ++ h20 ++ "<div id=b style='height:20px'></div></div>", 320);
    const doc = l.doc;
    // (320 - 2×16) / 3 = 96: the second item heads the second column.
    try expectNear(112, boxOf(l, doc, "#b").x);
    try expectNear(0, boxOf(l, doc, "#b").y);
    var id: BoxId = 0;
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == boxOf(l, doc, "#m").node) {
        id = @intCast(i);
    };
    const rows = columnRows(l, id);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    // Two of the three columns hold content: one rule.
    try std.testing.expectEqual(@as(u32, 2), rows[0].count);
    try expectNear(16, rows[0].gap);
    try expectNear(96, rows[0].col_w);
    try expectNear(20, rows[0].h);
}

test "layout: multicol: unequal items balance to the least height that fits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div id=m style='column-count:2;column-gap:0'><div style='height:10px'></div><div style='height:50px'></div><div id=u3 style='height:20px'></div><div id=u4 style='height:20px'></div><div style='height:10px'></div><div id=u6 style='height:30px'></div></div><p id=after style='margin:0;height:5px'></p>", 320);
    const doc = l.doc;
    // 140 over two columns: 70 leaves the third item over the first
    // column's bottom and the last over the second's; 80 fits.
    try expectNear(80, boxOf(l, doc, "#m").h);
    try expectNear(0, boxOf(l, doc, "#u3").x);
    try expectNear(60, boxOf(l, doc, "#u3").y);
    try expectNear(160, boxOf(l, doc, "#u4").x);
    try expectNear(0, boxOf(l, doc, "#u4").y);
    try expectNear(30, boxOf(l, doc, "#u6").y);
    // What follows the container follows its balanced height.
    try expectNear(80, boxOf(l, doc, "#after").y);
}

test "layout: multicol: break-inside avoid keeps an item whole, forced breaks start a column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = "<div style='height:20px'></div><div style='height:20px'></div><div id=b3 style='height:20px'></div>";
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'>" ++
        "<div style='column-count:2;column-gap:0'><div style='height:30px'></div><div id=free>" ++ items ++ "</div><div style='height:30px'></div></div>" ++
        "<div id=m style='column-count:2;column-gap:0'><div style='height:30px'></div><div id=kept style='page-break-inside:avoid'>" ++ items ++ "</div><div id=c style='height:30px'></div></div>" ++
        "<div id=f style='column-count:3;column-gap:0'><div style='height:20px'></div><div id=fb style='break-before:column;height:20px'></div><div style='height:20px'></div><div id=fd style='height:20px'></div></div>", 320);
    const doc = l.doc;
    // Free to break: 70 tall, the item's last child heads column two.
    try std.testing.expect(boxOf(l, doc, "#free").col_split);
    try expectNear(160, boxOf(l, doc, "#b3").x);
    try expectNear(0, boxOf(l, doc, "#b3").y);
    // Kept whole: the item stays in column one, 90 tall, what follows
    // heads column two.
    const m = boxOf(l, doc, "#m");
    try std.testing.expect(!boxOf(l, doc, "#kept").col_split);
    try expectNear(90, m.h);
    try expectNear(m.y + 30, boxOf(l, doc, "#kept").y);
    try expectNear(0, boxOf(l, doc, "#kept").x);
    try expectNear(160, boxOf(l, doc, "#c").x);
    try expectNear(m.y, boxOf(l, doc, "#c").y);
    // `break-before: column`: the second item heads column two, and the
    // fourth goes on to the third at the balanced height of 40.
    const f = boxOf(l, doc, "#f");
    try expectNear(40, f.h);
    try expectNear(106.667, boxOf(l, doc, "#fb").x);
    try expectNear(f.y, boxOf(l, doc, "#fb").y);
    try expectNear(213.333, boxOf(l, doc, "#fd").x);
}

test "layout: multicol: a constrained height overflows sideways, column-fill auto fills in turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const six = "<div style='height:20px'></div><div style='height:20px'></div><div style='height:20px'></div><div style='height:20px'></div><div class=five style='height:20px'></div><div class=six style='height:20px'></div>";
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div id=m style='column-count:2;column-gap:0;height:40px'>" ++ six ++ "</div><div id=n style='column-count:2;column-gap:0;height:100px;column-fill:auto'>" ++ six ++ "</div>", 320);
    const doc = l.doc;
    // 40 tall: three columns, the third outside the box to the right.
    try expectNear(40, boxOf(l, doc, "#m").h);
    try expectNear(320, boxOf(l, doc, "#m .five").x);
    try expectNear(0, boxOf(l, doc, "#m .five").y);
    // Filled in turn: five in the first column, the sixth heads the next.
    try expectNear(0, boxOf(l, doc, "#n .five").x);
    try expectNear(120, boxOf(l, doc, "#n .five").y);
    try expectNear(160, boxOf(l, doc, "#n .six").x);
    try expectNear(40, boxOf(l, doc, "#n .six").y);
}

test "layout: multicol: lines break between columns, a nested multicol is one unit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 19 cells of 8px a word, one word a line in a 160px column.
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<div id=t style='column-count:2;column-gap:0'>aaaaaaaaaaaaaaaaaaa bbbbbbbbbbbbbbbbbbb ccccccccccccccccccc ddddddddddddddddddd</div>" ++
        "<div id=o style='column-count:2;column-gap:0'><div style='height:20px'></div><div id=i style='column-count:2'><div style='height:20px'></div><div style='height:20px'></div><div id=i3 style='height:20px'></div><div style='height:20px'></div></div><div id=b style='height:20px'></div></div>", 320);
    const doc = l.doc;
    const t = boxOf(l, doc, "#t");
    try std.testing.expectEqual(@as(usize, 4), t.lines.items.len);
    try expectNear(40, t.h);
    try expectNear(160, t.lines.items[2].x);
    try expectNear(0, t.lines.items[2].y);
    try expectNear(160, l.fragments.get(t.lines.items[3].first_frag).x);
    // (The glyph cell sits 2px into its 20px line.)
    try expectNear(22, l.fragments.get(t.lines.items[3].first_frag).y);
    // The inner container is laid out in its own columns and moved whole.
    const o = boxOf(l, doc, "#o");
    const i = boxOf(l, doc, "#i");
    try std.testing.expect(!i.col_split);
    try expectNear(o.y + 20, i.y);
    try expectNear(40, i.h);
    // Its columns: (160 - 16) / 2 = 72 wide.
    try expectNear(88, boxOf(l, doc, "#i3").x);
    try expectNear(o.y + 20, boxOf(l, doc, "#i3").y);
    try expectNear(160, boxOf(l, doc, "#b").x);
    try expectNear(o.y, boxOf(l, doc, "#b").y);
    try expectNear(60, o.h);
}

test "layout: multicol: hit testing and geometry in the second column, a broken list's fragments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div id=m style='column-count:2;column-gap:0'><ul id=u style='margin:0;padding:0;list-style:none'><li><a href=x1>aaaa</a><li><a href=x2>aaaa</a><li><a href=x3>aaaa</a><li id=l4><a href=x4>aaaa</a><li><a href=x5>aaaa</a></ul></div>", 320);
    const doc = l.doc;
    // Five lines balance at 60: three, then two.
    const u = boxOf(l, doc, "#u");
    try std.testing.expect(u.col_split);
    // A script's rect for the list is the union of its fragments.
    try expectNear(0, u.x);
    try expectNear(0, u.y);
    try expectNear(320, u.w);
    try expectNear(60, u.h);
    try expectNear(160, boxOf(l, doc, "#l4").x);
    try expectNear(0, boxOf(l, doc, "#l4").y);
    var uid: BoxId = 0;
    for (0..l.boxes.len) |k| if (l.boxes.get(k).node == u.node) {
        uid = @intCast(k);
    };
    const pieces = columnPieces(l, uid);
    try std.testing.expectEqual(@as(usize, 2), pieces.len);
    try expectNear(60, pieces[0].h);
    try expectNear(160, pieces[1].dx);
    try expectNear(40, pieces[1].h);
    // The link in the second column is under the pointer there.
    const hit = hitTest(l, 170, 30, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(doc.isHtml(hit, "a"));
    try std.testing.expectEqualStrings("x5", doc.getAttr(hit, "href").?);
    // Below the second column's two items the list is not: the
    // container is hit, not the union around the list's fragments.
    const below = hitTest(l, 200, 50, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("m", doc.getAttr(below, "id").?);
}

test "layout: multicol: a spanner splits the columns into rows above and below it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div id=m style='column-count:2;column-gap:0'><div style='height:20px'></div><div id=b style='height:20px'></div><h2 id=s style='column-span:all;margin:0;height:10px'></h2><div id=c style='height:20px'></div><div id=d style='height:20px'></div></div>", 320);
    const doc = l.doc;
    try expectNear(160, boxOf(l, doc, "#b").x);
    try expectNear(0, boxOf(l, doc, "#b").y);
    // The spanner across the whole width below the first row.
    try expectNear(20, boxOf(l, doc, "#s").y);
    try expectNear(320, boxOf(l, doc, "#s").w);
    try expectNear(0, boxOf(l, doc, "#c").x);
    try expectNear(30, boxOf(l, doc, "#c").y);
    try expectNear(160, boxOf(l, doc, "#d").x);
    try expectNear(30, boxOf(l, doc, "#d").y);
    try expectNear(50, boxOf(l, doc, "#m").h);
}

test "layout: multicol: a shrink-to-fit parent takes the columns' intrinsic width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The text is 72px at most: two columns and a 10px gap are 154.
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div id=f style='float:left'><div style='column-count:2;column-gap:10px'>aaaa bbbb</div></div>", 320);
    try expectNear(154, boxOf(l, l.doc, "#f").w);
}

/// A stand-in picture provider: every `img` is a `w`×`h` bitmap.
const TestImages = struct {
    w: u32,
    h: u32,
    px: [4]u8 = .{ 0, 0, 0, 255 },

    fn get(ctx: *anyopaque, _: NodeId) ?Bitmap {
        const self: *TestImages = @ptrCast(@alignCast(ctx));
        return .{ .w = self.w, .h = self.h, .rgba = &self.px };
    }
    const vtable: Images.VTable = .{ .get = get };
    fn images(self: *TestImages) Images {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
};

fn layoutWithImages(a: std.mem.Allocator, src: []const u8, w: f64, imgs: *TestImages) !*Layout {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = w, .height = 300 };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: FixedFonts = .{};
    return layoutDocumentWith(a, doc, styles, fixed.fonts(), imgs.images(), w, 300);
}

// Google's home page on the board (2026-12-15): the search table sat at
// the left of a full-width window, under a centred logo. `<center>`
// centres block children as well as lines.
test "layout: center and align=center centre a narrower block, not only lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><center><form><table id=t cellpadding=0 cellspacing=0><tr><td style='width:100px'>x</td></tr></table></form><div id=d style='width:200px'>y</div><div id=l style='width:200px;text-align:left'><p id=p style='width:50px'>z</p></div></center><div align=center><div id=a style='width:100px'>w</div></div><div style='text-align:center'><div id=n style='width:100px'>v</div></div>", 1000);
    const doc = l.doc;
    try std.testing.expectEqual(@as(f64, 450), boxOf(l, doc, "#t").x);
    try std.testing.expectEqual(@as(f64, 400), boxOf(l, doc, "#d").x);
    try std.testing.expectEqual(@as(f64, 400), boxOf(l, doc, "#l").x);
    // Its own text-align ends it for what is inside.
    try std.testing.expectEqual(@as(f64, 400), boxOf(l, doc, "#p").x);
    try std.testing.expectEqual(@as(f64, 450), boxOf(l, doc, "#a").x);
    // Plain `text-align: center` moves lines only.
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#n").x);
}

// Wikipedia's Appearance panel (2026-12-15): `overflow-y: auto` around
// content exactly its height, summed in fractions where it was laid out
// and measured where the grid moved it, scrolled by 1e-14 and showed a
// thumb as tall as itself.
test "layout: a container whose content fits but for rounding does not scroll" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='display:grid;grid-template-rows:110.05px auto'><div></div><div><div id=s style='overflow:hidden auto;width:248px'><nav><div style='height:30px;margin-bottom:32px'></div></nav></div></div></div><div id=t style='overflow:auto;height:20px'><div style='height:30px'></div></div>", 400);
    var s: ?BoxId = null;
    var t: ?BoxId = null;
    for (0..l.boxes.len) |i| {
        if (l.boxes.get(i) == boxOf(l, l.doc, "#s")) s = @intCast(i);
        if (l.boxes.get(i) == boxOf(l, l.doc, "#t")) t = @intCast(i);
    }
    try std.testing.expectEqual(@as(f64, 0), scrollMax(l, s.?));
    try std.testing.expectEqual(@as(f64, 10), scrollMax(l, t.?));
}

// Wikipedia in a wide window (2026-12-15): the page container, `max-width:
// 99.75rem; margin: 0 auto`, sat at the left under its centred header —
// the auto margins were taken as 0 before max-width cut the width.
test "layout: auto margins centre a block that max-width narrows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div id=c style='max-width:500px;margin:0 auto;padding:0 20px;box-sizing:border-box'>x</div><div id=r style='max-width:300px;margin-left:auto'>y</div><div id=m style='max-width:300px;margin-left:10px'>z</div><div id=n style='min-width:600px;width:auto;margin:0 auto;padding-right:10px'>n</div><center><div id=w style='max-width:200px'>w</div></center>", 1000);
    const doc = l.doc;
    const c = boxOf(l, doc, "#c");
    try std.testing.expectEqual(@as(f64, 500), c.w);
    try std.testing.expectEqual(@as(f64, 250), c.x);
    // One auto margin takes all that is left.
    try std.testing.expectEqual(@as(f64, 700), boxOf(l, doc, "#r").x);
    // None: the box stays at its left margin.
    try std.testing.expectEqual(@as(f64, 10), boxOf(l, doc, "#m").x);
    // A min-width under the container's width changes nothing.
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#n").x);
    try std.testing.expectEqual(@as(f64, 1000), boxOf(l, doc, "#n").w);
    // Inside <center>, a width max-width gives is centred too.
    try std.testing.expectEqual(@as(f64, 400), boxOf(l, doc, "#w").x);
}

// Wikipedia's globe (2026-09-23): an absolutely positioned picture took
// the block path and was laid out 0 tall; a block picture that had not
// arrived collapsed through like an empty div.
test "layout: a picture keeps its size however it is laid out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var imgs: TestImages = .{ .w = 200, .h = 100 };
    const l = try layoutWithImages(a, "<body style='margin:0'><div style='position:relative'><img id=abs style='position:absolute;top:5px;left:7px' src=x></div><img id=blk style='display:block;margin:0 auto' src=x><img id=css style='display:block;width:50px;height:auto' width=200 height=100 src=x><div style='display:flex'><img id=flex src=x></div>", 400, &imgs);
    const doc = l.doc;
    const abs = boxOf(l, doc, "#abs");
    try std.testing.expectEqual(@as(f64, 200), abs.w);
    try std.testing.expectEqual(@as(f64, 100), abs.h);
    try std.testing.expectEqual(@as(f64, 7), abs.x);
    const blk = boxOf(l, doc, "#blk");
    // A block picture is its own width, centred by auto margins.
    try std.testing.expectEqual(@as(f64, 200), blk.w);
    try std.testing.expectEqual(@as(f64, 100), blk.h);
    try std.testing.expectEqual(@as(f64, 100), blk.x);
    // CSS width wins over the attribute; `height: auto` keeps the ratio.
    const css_img = boxOf(l, doc, "#css");
    try std.testing.expectEqual(@as(f64, 50), css_img.w);
    try std.testing.expectEqual(@as(f64, 25), css_img.h);
    const flex = boxOf(l, doc, "#flex");
    try std.testing.expectEqual(@as(f64, 100), flex.h);
}

test "layout: size attributes are hints, and give a ratio before the picture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><img id=hint width=120 height=60><img id=ratio style='width:60px' width=120 height=60><img id=none>", 400);
    const doc = l.doc;
    try std.testing.expectEqual(@as(f64, 120), boxOf(l, doc, "#hint").w);
    try std.testing.expectEqual(@as(f64, 60), boxOf(l, doc, "#hint").h);
    // The author's width wins over the hint and the attribute's height
    // stands (the presentational hint is a declaration like any other).
    try std.testing.expectEqual(@as(f64, 60), boxOf(l, doc, "#ratio").w);
    try std.testing.expectEqual(@as(f64, 60), boxOf(l, doc, "#ratio").h);
    // A picture with no size that has not arrived takes no room.
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, doc, "#none").w);
}

// Google's bar (2026-09-23): measuring a container's widths laid its
// inline-blocks out, and every measurement added another set of lines —
// "Gmail" painted four times, each pass a little further along.
test "layout: an inline-block measured and laid out again keeps one set of lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><div style='display:flex;justify-content:flex-end'><div style='display:inline-block'><a id=g style='display:inline-block;padding:0 4px'>Gmail</a> <a style='display:inline-block'>Images</a></div></div>", 400);
    const doc = l.doc;
    const g = boxOf(l, doc, "#g");
    try std.testing.expectEqual(@as(usize, 1), g.lines.items.len);
    var live: usize = 0;
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (!f.dead and std.mem.eql(u8, f.text, "Gmail")) live += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), live);
}

test "layout: an absolute inside an absolute is laid out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><div style='position:absolute;top:10px;left:10px;width:100px;height:100px'><div id=in style='position:absolute;top:5px;left:5px;width:20px;height:20px'></div></div>", 400);
    const inner = boxOf(l, l.doc, "#in");
    try std.testing.expectEqual(@as(f64, 15), inner.x);
    try std.testing.expectEqual(@as(f64, 15), inner.y);
    try std.testing.expectEqual(@as(f64, 20), inner.h);
}

// Wikipedia's search row: a 44px field with `vertical-align: middle` sat
// 36px down its line — the line's height counted the shift the wrong way.
test "layout: a middle-aligned atomic grows its line on both sides of the baseline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0;font-size:16px;line-height:20px'><div id=line><span id=box style='display:inline-block;height:40px;width:10px;vertical-align:middle'></span>x</div>", 400);
    const doc = l.doc;
    const line = boxOf(l, doc, "#line");
    const box = boxOf(l, doc, "#box");
    // The box starts at the line's top, not below it.
    try std.testing.expectEqual(line.y, box.y);
    try std.testing.expect(line.h >= 40 and line.h < 50);
}

test "layout: a button's content is laid out like any box's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><button id=b>\n<i id=i style='display:inline-block;width:22px;height:22px'></i>\n</button>", 400);
    const doc = l.doc;
    const i = boxOf(l, doc, "#i");
    const b = boxOf(l, doc, "#b");
    try std.testing.expectEqual(@as(f64, 22), i.h);
    try std.testing.expect(i.x > b.x and i.x + i.w < b.x + b.w);
}

test "layout: a table sizes its columns from its cells and its rows from the tallest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // FixedFonts: 16px text is 8px a character.
    const l = try layoutText(a, "<body style='margin:0;font-size:16px;line-height:20px'><table id=t cellspacing=4 cellpadding=0><tr><td id=a>aaaa</td><td id=b>bb</td></tr><tr><td id=c colspan=2>cccccccccccccccc</td></tr><tr><td id=d style='height:50px'>d</td><td id=e style='vertical-align:bottom'>e</td></tr></table>", 400);
    const doc = l.doc;
    const t = boxOf(l, doc, "#t");
    const ba = boxOf(l, doc, "#a");
    const bb = boxOf(l, doc, "#b");
    const bc = boxOf(l, doc, "#c");
    const bd = boxOf(l, doc, "#d");
    const be = boxOf(l, doc, "#e");
    // Shrink-to-fit: the spanning cell's 128px is the widest need.
    try std.testing.expectEqual(@as(f64, 4 + 128 + 4), t.w);
    try std.testing.expectEqual(@as(f64, 4), ba.x);
    try std.testing.expectEqual(ba.x + ba.w + 4, bb.x);
    try std.testing.expectEqual(@as(f64, 128), bc.w);
    // Cells in a row share its top and its height.
    try std.testing.expectEqual(bd.y, be.y);
    try std.testing.expectApproxEqAbs(@as(f64, 50), be.h, 0.001);
    // A bottom-aligned cell's line sits at the bottom.
    try std.testing.expect(be.lines.items[0].y > be.y + 20);
    try std.testing.expectApproxEqAbs(ba.y + ba.h + 4, bc.y, 0.001);
}

test "layout: a picture with a percentage max-width shrinks to a fixed-width table" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><table id=t style='width:200px;border-spacing:0'><tr><td style='padding:0'><img id=i width=300 height=100 style='max-width:100%'></td></tr></table>", 600);
    const t = boxOf(l, l.doc, "#t");
    try std.testing.expectApproxEqAbs(@as(f64, 200), t.w, 0.5);
    const i = boxOf(l, l.doc, "#i");
    try std.testing.expect(i.w <= 200.5);
    try std.testing.expect(i.w >= 199.5);
}

test "layout: a table narrower than its columns' minimums widens to them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><table id=t style='width:50px;border-spacing:0'><tr><td style='padding:0'><div style='width:120px;height:10px'></div></td></tr></table>", 600);
    const t = boxOf(l, l.doc, "#t");
    try std.testing.expect(t.w >= 120);
}

test "layout: percentage columns widen an auto table and take their share" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0;font-size:16px'><table cellspacing=0 cellpadding=0><tr><td id=l width='25%'>x</td><td id=m>mmmmmmmmmmmmmmmmmmmm</td><td id=r width='25%'>y</td></tr></table>", 800);
    const doc = l.doc;
    const m = boxOf(l, doc, "#m");
    const left = boxOf(l, doc, "#l");
    // The middle's 160px is half: the table is 320 and each side 80.
    try std.testing.expectEqual(@as(f64, 160), m.w);
    try std.testing.expectEqual(@as(f64, 80), left.w);
    try std.testing.expectEqual(@as(f64, 80), m.x);
}

test "layout: table-cell boxes outside a table get an anonymous one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0;font-size:16px'><div><div id=x style='display:table-cell;width:100px'>a</div><div id=y style='display:table-cell;width:50px'>b</div></div>", 400);
    const doc = l.doc;
    const x = boxOf(l, doc, "#x");
    const y = boxOf(l, doc, "#y");
    try std.testing.expectEqual(x.y, y.y);
    try std.testing.expectEqual(@as(f64, 100), x.w);
    try std.testing.expectEqual(x.x + 100, y.x);
}

// Hacker News (2026-09-23): no doctype, so quirks mode — its tables do
// not inherit `<center>`'s alignment, and a line whose text is all in
// inline boxes is only as tall as that text.
test "layout: quirks mode resets tables and drops the strut from text-less roots" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<body style='margin:0;font-size:32px'><center><table cellspacing=0 cellpadding=0 width=400><tr><td id=c><span id=s style='font-size:10px;line-height:12px'>x</span></td></tr></table></center>";
    const quirky = try layoutText(a, src, 400);
    const cq = boxOf(quirky, quirky.doc, "#c");
    try std.testing.expectEqual(@as(f64, 12), cq.h);
    // The span's text starts at the cell's left (not centred).
    var text_x: f64 = -1;
    for (0..quirky.fragments.len) |fi| {
        const f = quirky.fragments.get(fi);
        if (!f.dead and std.mem.eql(u8, f.text, "x")) text_x = f.x;
    }
    try std.testing.expectEqual(@as(f64, 0), text_x);
    const standard = try layoutText(a, try std.mem.concat(a, u8, &.{ "<!DOCTYPE html>", src }), 400);
    const cs = boxOf(standard, standard.doc, "#c");
    try std.testing.expect(cs.h > 30);
}

// A site's search field (2026-12-19): `flex: 1` in a 40 px pill after a
// chip, its line 24 px. Its height followed its width as a picture's
// does (368 wide: 47 tall), so the pill grew and the placeholder sat
// off its middle; and its `line-height` was not its line.
test "layout: a text field along a flex line keeps its line's height, not a ratio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:14px'><div style='display:flex;align-items:center;padding:8px;width:384px;box-sizing:border-box'><span style='width:40px;flex:none'>c</span><input id=i style='flex:1;border:0;padding:1px 2px;line-height:24px'></div><div style='display:flex'><input id=s style='flex:1;border:0;padding:0;font:14px sans-serif'></div><textarea id=t style='font:10px monospace;line-height:12px;border:0;padding:0'></textarea>", 400);
    const doc = l.doc;
    const i = boxOf(l, doc, "#i");
    try std.testing.expectEqual(@as(f64, 328), i.w);
    try std.testing.expectEqual(@as(f64, 26), i.h);
    // Stretched along a row of its own: its own line, not 368 / 8.
    try std.testing.expect(boxOf(l, doc, "#s").h < 20);
    // A textarea is two rows by default.
    try std.testing.expectEqual(@as(f64, 24), boxOf(l, doc, "#t").h);
}

test "layout: an inline svg with only a viewBox fills its container's width" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='width:24px'><svg id=s viewBox='0 0 24 12'><path d='M0 0h24v12z'/></svg></div><svg id=t width=30 height=10></svg>", 400);
    const doc = l.doc;
    const s = boxOf(l, doc, "#s");
    try std.testing.expectEqual(@as(f64, 24), s.w);
    try std.testing.expectEqual(@as(f64, 12), s.h);
    try std.testing.expectEqual(@as(f64, 30), boxOf(l, doc, "#t").w);
}

test "layout: grid tracks — fixed, fr, auto — with gaps and explicit placement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div style='display:grid;grid-template-columns:100px 1fr 2fr;column-gap:10px;row-gap:5px'><div id=a>a</div><div id=b>b</div><div id=c>c</div><div id=d style='grid-column:2 / 4'>d</div><div id=e style='grid-row:3;grid-column:1'>e</div></div>", 400);
    const doc = l.doc;
    const ba = boxOf(l, doc, "#a");
    const bb = boxOf(l, doc, "#b");
    const bc = boxOf(l, doc, "#c");
    const bd = boxOf(l, doc, "#d");
    const be = boxOf(l, doc, "#e");
    // 400 - 100 - 20 = 280 for 3fr: 93.33 and 186.67.
    try std.testing.expectEqual(@as(f64, 100), ba.w);
    try std.testing.expectEqual(@as(f64, 110), bb.x);
    try std.testing.expectApproxEqAbs(@as(f64, 280.0 / 3.0), bb.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 400), bc.x + bc.w, 0.01);
    // The spanning item covers columns 2 and 3 and the gap between.
    try std.testing.expectEqual(@as(f64, 110), bd.x);
    try std.testing.expectApproxEqAbs(@as(f64, 290), bd.w, 0.01);
    try std.testing.expectEqual(ba.y + 20 + 5, bd.y);
    try std.testing.expectEqual(bd.y + 20 + 5, be.y);
}

test "layout: grid areas, auto-fill and auto-placement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div style=\"display:grid;grid-template-columns:120px 1fr;grid-template-areas:'side main' 'foot foot'\"><div id=m style='grid-area:main'>m</div><div id=s style='grid-area:side'>s</div><div id=f style='grid-area:foot'>f</div></div><div style='display:grid;grid-template-columns:repeat(auto-fill, 100px)'><i id=i1>1</i><i id=i2>2</i><i id=i3>3</i><i id=i4>4</i><i id=i5>5</i></div>", 400);
    const doc = l.doc;
    const m = boxOf(l, doc, "#m");
    const s = boxOf(l, doc, "#s");
    const f = boxOf(l, doc, "#f");
    try std.testing.expectEqual(@as(f64, 0), s.x);
    try std.testing.expectEqual(@as(f64, 120), m.x);
    try std.testing.expectEqual(m.y, s.y);
    try std.testing.expectEqual(@as(f64, 400), f.w);
    try std.testing.expect(f.y > m.y);
    // Four 100px columns fit in 400: the fifth item wraps.
    const r1 = boxOf(l, doc, "#i4");
    const r2 = boxOf(l, doc, "#i5");
    try std.testing.expectEqual(@as(f64, 300), r1.x);
    try std.testing.expectEqual(@as(f64, 0), r2.x);
    try std.testing.expect(r2.y > r1.y);
}

// GitHub (2026-09-23): `flex: 1 1 0` was dropped whole for its
// unitless zero, so a `width:100%` item took the line and the sidebar
// wrapped below it.
test "layout: flex 1 1 0 shares the line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='display:flex;flex-wrap:wrap'><div id=c style='flex:1 1 0;width:100%'>c</div><div id=p style='width:100px'>p</div></div>", 400);
    const doc = l.doc;
    try std.testing.expectEqual(@as(f64, 300), boxOf(l, doc, "#c").w);
    try std.testing.expectEqual(@as(f64, 300), boxOf(l, doc, "#p").x);
}

// GitHub's file names: a `max-width:100%` inline-block measured inside
// a flex item came out 0 wide.
test "layout: a percentage size is auto while intrinsic widths are measured" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px'><div style='display:flex'><div id=o style='overflow:hidden'><span style='display:inline-block;max-width:100%;white-space:nowrap'>abcdef</span></div></div>", 400);
    try std.testing.expectEqual(@as(f64, 48), boxOf(l, l.doc, "#o").w);
}

test "layout: translate moves a box after layout; logical margins are physical" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='position:relative;height:100px'><div id=t style='position:absolute;top:50%;width:20px;height:20px;transform:translateY(-50%) translateX(5px)'></div></div><div id=m style='margin-inline-start:12px;padding-block:3px 4px'></div>", 400);
    const t = boxOf(l, l.doc, "#t");
    try std.testing.expectEqual(@as(f64, 40), t.y);
    try std.testing.expectEqual(@as(f64, 5), t.x);
    const m = boxOf(l, l.doc, "#m");
    try std.testing.expectEqual(@as(f64, 12), m.x);
    try std.testing.expectEqual(@as(f64, 7), m.h);
}

// Lite CNN: `<a>headline </a>` at a line's end underlined the space.
test "layout: a trailing space inside a closing inline box comes off the line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px'><div style='width:64px'><a id=a href=x>aaaa </a>bbbbbbbb</div>", 400);
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.dead or f.kind != .inline_span) continue;
        // The link's span ends where its text does: 4 cells.
        try std.testing.expectEqual(@as(f64, 32), f.w);
    }
}

// The Python docs' contents: an item whose text is an anonymous block
// before a nested list had no bullet.
test "layout: an item that starts with a block still has its marker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><ul style='margin:0;padding-left:40px'><li id=i>text<ul><li>inner</li></ul></li></ul>", 400);
    const li = boxOf(l, l.doc, "#i");
    try std.testing.expectEqual(@as(usize, 1), li.lines.items.len);
    const f = l.fragments.get(li.lines.items[0].first_frag);
    try std.testing.expect(f.kind == .marker);
    try std.testing.expectEqual(li.y, li.lines.items[0].y);
}

// GitHub's narrow layout: `flex: 1 1 0` in an indefinite column made the
// content 0 tall; a flex item's automatic minimum is its content.
test "layout: a column item's automatic minimum height is its content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div style='display:flex;flex-direction:column'><div id=c style='flex:1 1 0'><p style='margin:0'>a</p><p style='margin:0'>b</p></div><div id=n style='flex:1 1 0;overflow:hidden'>x</div></div>", 400);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#c").h);
    // Not so for one that clips its overflow.
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, l.doc, "#n").h);
}

// Google's bar: a float holding the apps grid and a Sign in button of
// `min-width: 85px` was sized from the button's text alone, so the
// button wrapped below and the grid rose out of the bar.
test "layout: min-width and max-width bound a box's intrinsic widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div id=f style='float:right;white-space:nowrap'><span id=g style='display:inline-block;width:40px;height:10px'></span><a id=b style='display:inline-block;min-width:85px;white-space:normal'>ab</a></div><div id=m style='float:left'><span style='display:inline-block;max-width:30px;padding:0 5px'>abcdefgh</span></div>", 400);
    const f = boxOf(l, l.doc, "#f");
    try std.testing.expectEqual(@as(f64, 125), f.w);
    try std.testing.expectEqual(@as(f64, 400 - 125), f.x);
    // The button sits on the grid's line, after it.
    try std.testing.expectEqual(f.x + 40, boxOf(l, l.doc, "#b").x);
    // max-width: 30px of content and 10px of padding.
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#m").w);
}

// A line with no wrap opportunity overflows: the engine broke before any
// item that did not fit, so `nowrap` text wrapped at its spaces, a word
// wrapped where markup split it, and Google's bar put its button under
// the apps grid.
test "layout: nowrap and a word split by markup do not wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<div id=t style='width:50px;white-space:nowrap'>aaaa bbbb cccc</div>" ++
        "<div id=w style='width:40px'>aaaa<b>bbbb</b> cc</div>" ++
        "<div id=n style='width:50px;white-space:nowrap'><span id=n1 style='display:inline-block;width:40px;height:10px'></span><span id=n2 style='display:inline-block;width:40px;height:10px;white-space:normal'></span></div>" ++
        "<div style='width:50px'><span id=o1 style='display:inline-block;width:40px;height:10px'></span><span id=o2 style='display:inline-block;width:40px;height:10px'></span></div>", 400);
    try std.testing.expectEqual(@as(f64, 20), boxOf(l, l.doc, "#t").h);
    // "aaaabbbb" overflows its line; the space after it is where it wraps.
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#w").h);
    try std.testing.expectEqual(boxOf(l, l.doc, "#n1").y, boxOf(l, l.doc, "#n2").y);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#n2").x);
    // In wrapping white-space an atomic inline may start a line.
    try std.testing.expect(boxOf(l, l.doc, "#o2").y > boxOf(l, l.doc, "#o1").y);
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, l.doc, "#o2").x);
}

// ------------------------------------------------- generated content

/// The text of `id`'s line fragments, in order, joined.
fn lineText(l: *const Layout, b: *const Box, buf: []u8) []const u8 {
    var n: usize = 0;
    for (b.lines.items) |ln| {
        var k: u32 = 0;
        while (k < ln.frag_count) : (k += 1) {
            const f = l.fragments.get(ln.first_frag + k);
            if (f.kind != .text) continue;
            @memcpy(buf[n .. n + f.text.len], f.text);
            n += f.text.len;
        }
    }
    return buf[0..n];
}

// Every clearfix on the web (`.cf::after{content:"";display:table;
// clear:both}`) and the portal's "(bokmål · nynorsk)" separators: the
// engine parsed `::before`/`::after` and built no box, so floats hung
// out of their lists (the portal's badges, 0 px tall instead of 46).
test "layout: ::before and ::after generate boxes: text, attr(), a clearfix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><style>" ++
        "p::before{content:'ab'} p::after{content:attr(data-x) '!'} " ++
        ".cf::after{content:'';display:table;clear:both} " ++
        "#n::before{content:none} #n::after{color:red} " ++
        "#b::before{content:'x';display:block;height:30px}</style>" ++
        "<body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<p id=p data-x=yz style='margin:0'>cd</p>" ++
        "<div id=c class=cf><div style='float:left;width:10px;height:46px'></div></div>" ++
        "<div id=n>q</div><div id=b>k</div>", 400);
    var buf: [64]u8 = undefined;
    const p = boxOf(l, l.doc, "#p");
    try std.testing.expectEqualStrings("abcdyz!", lineText(l, p, &buf));
    // The element's own text sits after the two generated cells.
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .text and std.mem.eql(u8, f.text, "cd")) try std.testing.expectEqual(@as(f64, 16), f.x);
    }
    // The clearfix's table clears the float: the list holds it.
    try std.testing.expectEqual(@as(f64, 46), boxOf(l, l.doc, "#c").h);
    // `content: none`, or no `content` at all: no box.
    const nb = boxOf(l, l.doc, "#n");
    try std.testing.expectEqualStrings("q", lineText(l, nb, &buf));
    try std.testing.expectEqual(@as(usize, 1), nb.children.items.len);
    // A block `::before`: its own height, the element's text after it.
    try std.testing.expectEqual(@as(f64, 50), boxOf(l, l.doc, "#b").h);
    // A hit on generated text is its originating element's.
    try std.testing.expectEqual(p.node, hitTest(l, 4, p.y + 5, 0));
    // The generated boxes carry no node and say so.
    const first = l.get(p.children.items[0]);
    try std.testing.expect(first.generated and first.node == null);
}

// ------------------------------------------- floats in a new formatting context

// Wikipedia's portal (`nav.other-projects`, an inline-block of twelve
// floated projects, 0 px tall for 360) and the Main Page's footer icons
// (a float holding floats, 0×0 for 423×56): with whitespace between the
// floats the box has inline content, and only a box of block children
// reached past its floats.
test "layout: every formatting-context root grows to hold its floats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fl = "<div style='float:left;width:30px;height:40px'></div> <div style='float:left;width:30px;height:25px;margin-bottom:5px'></div> ";
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<nav id=ib style='display:inline-block;width:200px'> " ++ fl ++ "</nav>" ++
        "<div><ul id=fl style='float:right;margin:0;padding:0'> " ++ fl ++ "</ul></div>" ++
        "<div id=ov style='overflow:hidden'> " ++ fl ++ "</div>" ++
        "<div id=fr style='display:flow-root'>" ++ fl ++ "</div>" ++
        "<div style='display:flex'><div id=fi> " ++ fl ++ "</div></div>" ++
        "<table><tr><td id=td style='padding:0'> " ++ fl ++ "</td></tr></table>" ++
        "<div style='position:relative'><div id=ab style='position:absolute'> " ++ fl ++ "</div></div>" ++
        "<div id=mc style='column-count:1'> " ++ fl ++ "</div>" ++
        "<div id=plain> " ++ fl ++ "</div>", 400);
    for ([_][]const u8{ "#ib", "#fl", "#ov", "#fr", "#fi", "#td", "#ab", "#mc" }) |sel| {
        std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, sel).h) catch |e| {
            const bx = boxOf(l, l.doc, sel);
            std.debug.print("{s}: {d} w {d} y {d}\n", .{ sel, bx.h, bx.w, bx.y });
            for (bx.children.items) |c| std.debug.print("  {s} {d},{d} {d}x{d}\n", .{ @tagName(l.get(c).kind), l.get(c).x, l.get(c).y, l.get(c).w, l.get(c).h });
            return e;
        };
    }
    // The float shrinks to its floats' width.
    try std.testing.expectEqual(@as(f64, 60), boxOf(l, l.doc, "#fl").w);
    // A block that is no root does not.
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, l.doc, "#plain").h);
}

// ------------------------------------------------------------ the root

// Wikipedia's portal sat 36 px high (2026-12-15): `body`'s margin
// collapsed through `html` (a root's never does), and `body { overflow-x:
// hidden }` was taken as the body's own — it belongs to the viewport — so
// the body was a formatting context that kept `main`'s margin inside.
test "layout: the root's margins do not collapse; body's overflow is the viewport's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><html><body style='margin:8px;overflow-x:hidden'><main id=m style='margin-top:40px;height:10px'></main></body></html>", 400);
    const html_box = boxOf(l, l.doc, "html");
    const body_box = boxOf(l, l.doc, "body");
    try std.testing.expectEqual(@as(f64, 0), html_box.y);
    // main's margin collapses with body's (8 and 40: 40), inside html.
    try std.testing.expectEqual(@as(f64, 40), body_box.y);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#m").y);
    try std.testing.expectEqual(@as(f64, 58), html_box.h);
    // The body does not clip; the viewport has its overflow.
    try std.testing.expect(!clipsOverflow(body_box));
    try std.testing.expectEqual(style.Overflow.hidden, l.viewport_overflow[0]);
    // html's own overflow goes to the viewport before body's does.
    const l2 = try layoutText(a, "<!DOCTYPE html><html style='overflow:hidden'><body style='overflow:auto'>x</body></html>", 400);
    try std.testing.expect(!clipsOverflow(boxOf(l2, l2.doc, "html")));
    try std.testing.expect(clipsOverflow(boxOf(l2, l2.doc, "body")));
}

// `html, body { height: 100% }` gave body 0: a percentage height
// resolved against its parent's laid-out height, which a block only has
// once its children are done.
test "layout: a percentage height against a definite ancestor chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><html style='height:100%'><body style='height:100%;margin:0'><div id=a style='height:50%'><div id=b style='height:50%;box-sizing:border-box;padding:5px'></div></div><div id=c style='height:20px'><div id=d style='height:50%'></div></div><div id=e><div id=f style='height:50%'>x</div></div></body></html>", 400);
    try std.testing.expectEqual(@as(f64, 300), boxOf(l, l.doc, "body").h);
    try std.testing.expectEqual(@as(f64, 150), boxOf(l, l.doc, "#a").h);
    try std.testing.expectEqual(@as(f64, 75), boxOf(l, l.doc, "#b").h);
    try std.testing.expectEqual(@as(f64, 10), boxOf(l, l.doc, "#d").h);
    // Against an auto height: auto.
    try std.testing.expect(boxOf(l, l.doc, "#f").h < 30);
}

// Reddit's gallery: a picture at `height: 100%` in a 540 px slide took
// the height its ratio gave its width instead.
test "layout: a replaced element's percentage height and max-height are of its containing block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'>" ++
        "<div style='display:flex;height:40px;width:300px'><img id=a width=300 height=400 style='width:100%;height:100%'></div>" ++
        "<div style='height:60px;width:300px'><img id=b width=300 height=400 style='width:30px;height:50%'><img id=c width=300 height=400 style='max-height:50%'></div>" ++
        "<div style='width:300px'><img id=d width=30 height=40 style='height:50%'></div>" ++
        "<div style='position:relative;height:80px;width:300px;border-top:5px solid'><p style='margin:0;height:10px'><img id=e width=300 height=400 style='position:absolute;top:0;left:0;width:100%;height:100%'></p></div></body>", 400);
    // Absolutely positioned: of its containing block, not its parent.
    try std.testing.expectEqual(@as(f64, 80), boxOf(l, l.doc, "#e").h);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#a").h);
    try std.testing.expectEqual(@as(f64, 30), boxOf(l, l.doc, "#b").h);
    // A max-height in percent caps it (the width is the attribute's).
    try std.testing.expectEqual(@as(f64, 30), boxOf(l, l.doc, "#c").h);
    try std.testing.expectEqual(@as(f64, 300), boxOf(l, l.doc, "#c").w);
    // Against an auto height: auto, the attributes' size.
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#d").h);
}

// ------------------------------------------- the static position

// Vector's visually hidden "Save" label (`position: absolute`, no
// insets) inside a centring inline-flex button landed at its containing
// block's corner, 1,229 px left of Chrome's: the engine had no static
// position at all.
test "layout: an absolute box with auto insets sits at its static position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div style='position:relative;padding:10px'>" ++
        "<p style='margin:0 0 6px;height:30px'></p><div id=blk style='position:absolute;width:5px;height:5px'></div>" ++
        "<div style='padding-left:7px'>aaaa<span id=inl style='position:absolute;width:5px;height:5px'></span>bb</div>" ++
        "<a style='display:inline-flex;width:32px;height:32px;align-items:center;justify-content:center'><span>i</span><span id=fl style='position:absolute;width:1px;height:1px'></span></a>" ++
        "<div style='display:flex;justify-content:flex-end;width:100px;height:20px'><i id=fe style='position:absolute;width:10px;height:4px;top:2px'></i></div>" ++
        "<div id=lt style='position:absolute;left:3px;width:2px;height:2px'></div></div>", 400);
    // Block flow: after the p and its bottom margin, at the content edge.
    try std.testing.expectEqual(@as(f64, 10), boxOf(l, l.doc, "#blk").x);
    try std.testing.expectEqual(@as(f64, 46), boxOf(l, l.doc, "#blk").y);
    // Inline flow: where the pen stood, after "aaaa" (4 cells of 8).
    const inl = boxOf(l, l.doc, "#inl");
    try std.testing.expectEqual(@as(f64, 10 + 7 + 32), inl.x);
    try std.testing.expectEqual(@as(f64, 46), inl.y);
    // A flex container centres it as its only item would be.
    const fl = boxOf(l, l.doc, "#fl");
    const btn = l.get(fl.parent.?);
    try std.testing.expectEqual(btn.contentX() + 15.5, fl.x);
    try std.testing.expectEqual(btn.contentY() + 15.5, fl.y);
    // justify-content: flex-end puts it at the end; `top` (against the
    // padding box) still rules y.
    const fe = boxOf(l, l.doc, "#fe");
    try std.testing.expectEqual(@as(f64, 10 + 90), fe.x);
    try std.testing.expectEqual(@as(f64, 2), fe.y);
    // An inset on the axis wins over the static position.
    try std.testing.expectEqual(@as(f64, 3), boxOf(l, l.doc, "#lt").x);
}

// ------------------------------------------- lines beside a float

// The Main Page's featured article: a float, an empty span, then the
// paragraph. The span's anonymous block collapses through, and the
// paragraph's top margin — already above the parent with the collapsed
// top — was added again: the text sat 8 px low against its float and
// went back to full width a line early.
test "layout: a first child's margin collapses through an empty block before it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div style='height:10px'></div>" ++
        "<div id=t><div id=f style='float:left;width:10px;height:30px;margin-top:8px'></div><span>\n</span><p id=p style='margin:8px 0'>aa</p></div>", 400);
    const t = boxOf(l, l.doc, "#t");
    const p = boxOf(l, l.doc, "#p");
    // The p's margin is outside the parent, collapsed with its top.
    try std.testing.expectEqual(@as(f64, 18), t.y);
    try std.testing.expectEqual(t.y, p.y);
    try std.testing.expectEqual(t.y + 8, boxOf(l, l.doc, "#f").y);
    try std.testing.expectEqual(@as(f64, 20), t.h);
}

// Vector's page container at 1000 px: an empty site notice (`margin:
// 24px 0`) first, then the columns. Its two margins and the container's
// top are one collapsed margin above the container; the bottom one came
// back below it, and everything after sat 24 px low.
test "layout: an empty first child's bottom margin is in the collapsed top" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='padding-top:1px'><div id=c><div><div id=n style='margin:24px 0'></div></div><div id=s style='height:10px'></div></div></div>", 400);
    const c = boxOf(l, l.doc, "#c");
    try std.testing.expectEqual(@as(f64, 25), c.y);
    try std.testing.expectEqual(c.y, boxOf(l, l.doc, "#s").y);
    try std.testing.expectEqual(@as(f64, 10), c.h);
}

// ------------------------------------------- an inline holding blocks

// Google's `span#footer` holds two blocks and no text: split around
// them (CSS 2.1 §9.2.1.1), its one piece had no fragment and the span no
// box at all, where Chrome's covers the blocks.
test "layout: an inline broken by blocks still covers them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'><div>x<span id=s><div id=d style='height:10px;margin-left:5px'></div><p style='margin:0;height:5px'></p></span><span id=n>y</span></div>", 400);
    // The first piece (empty, kept for the inline's opening edge).
    var first: ?BoxId = null;
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == boxOf(l, l.doc, "#s").node) {
        if (first == null) first = @intCast(i);
        try std.testing.expect(l.boxes.get(i).split);
    };
    const r = hoistedRect(l, first.?).?;
    try std.testing.expectEqual(@as(f64, 20), r[1]);
    try std.testing.expectEqual(@as(f64, 15), r[3]);
    try std.testing.expectEqual(@as(f64, 0), r[0]);
    try std.testing.expectEqual(@as(f64, 400), r[2]);
    // An inline that was not split holds no blocks.
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == boxOf(l, l.doc, "#n").node) {
        try std.testing.expect(hoistedRect(l, @intCast(i)) == null);
    };
}

// ------------------------------------------- column balancing

// The portal's language list was balanced exactly as Chrome balances it
// wherever the items were as tall; it went one column off because
// "Emigliàn–Rumagnòl" wrapped at its en dash in Chrome (an item two
// lines tall) and overflowed its column here (one line).
test "layout: a line may break after a dash inside a word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<div id=en style='width:80px'>aaaa\u{2013}bbbbbb</div><div id=hy style='width:80px'>aaaa-bbbbbb</div>" ++
        "<div id=num style='width:40px'>aa-55555</div><div id=lead style='width:40px'>-aaaaaa</div>" ++
        "<div style='width:0'><span id=f style='float:left'>aaa-bbbb</span></div>", 400);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#en").h);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#hy").h);
    // Not before a digit, not after a leading dash.
    try std.testing.expectEqual(@as(f64, 20), boxOf(l, l.doc, "#num").h);
    try std.testing.expectEqual(@as(f64, 20), boxOf(l, l.doc, "#lead").h);
    // The min-content width breaks there too: "bbbb" is the widest piece.
    try std.testing.expectEqual(@as(f64, 32), boxOf(l, l.doc, "#f").w);
}

// ------------------------------------------- intrinsic width keywords

// Vector's dropdown menus are `width: max-content` boxes absolutely
// positioned in a narrow button; the keyword was invalid here, the
// width auto, and shrink-to-fit gave the button's room: 64 px short.
test "layout: width: min-content, max-content and fit-content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0;font-size:16px;line-height:20px'>" ++
        "<div style='position:relative;width:20px'><div id=m style='position:absolute;width:max-content;padding:0 4px'>aaaa bbbb</div></div>" ++
        "<div id=n style='width:min-content'>aaaa bbbb</div><div id=f style='width:fit-content'>aa</div>" ++
        "<span id=i style='display:inline-block;width:max-content'>aa bb</span><div id=x style='width:max-content;max-width:40px'>aaaa bbbb</div>", 400);
    try std.testing.expectEqual(@as(f64, 72 + 8), boxOf(l, l.doc, "#m").w);
    try std.testing.expectEqual(@as(f64, 32), boxOf(l, l.doc, "#n").w);
    try std.testing.expectEqual(@as(f64, 16), boxOf(l, l.doc, "#f").w);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#i").w);
    try std.testing.expectEqual(@as(f64, 40), boxOf(l, l.doc, "#x").w);
}

// Vector's grid at 1920 px: the site notice (`margin: 24px 0`, empty)
// inside a grid item. A grid or flex item is a formatting context of its
// own; the margin collapsed through it and was lost.
test "layout: a margin does not collapse through a flex or grid item" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'>" ++
        "<div style='display:grid'><div id=g><div id=n style='margin:24px 0'></div></div><div id=g2 style='height:5px'></div></div>" ++
        "<div style='display:flex;flex-direction:column'><div id=f><p id=p style='margin:10px 0;height:5px'></p></div></div>", 400);
    // The empty notice's two margins are one, inside the item (Chrome:
    // the item 24 tall, the notice at its foot).
    try std.testing.expectEqual(@as(f64, 24), boxOf(l, l.doc, "#g").h);
    try std.testing.expectEqual(@as(f64, 24), boxOf(l, l.doc, "#n").y);
    try std.testing.expectEqual(@as(f64, 24), boxOf(l, l.doc, "#g2").y);
    const f = boxOf(l, l.doc, "#f");
    try std.testing.expectEqual(@as(f64, 25), f.h);
    try std.testing.expectEqual(f.y + 10, boxOf(l, l.doc, "#p").y);
}

// Wikipedia's `html, body { height: 100% }`: the root element's box is
// the viewport's height, the content runs on below it, and the
// document is as tall as the content (the scrollable overflow).
test "layout: the document reaches the content past a root of fixed height" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><html style='height:100%'><body style='height:100%;margin:0'><div style='height:700px'></div><div style='overflow:hidden;height:10px'><div style='height:5000px'></div></div></body></html>", 400);
    try std.testing.expectEqual(@as(f64, 300), boxOf(l, l.doc, "body").h);
    // 710: the clipped child does not count.
    try std.testing.expectEqual(@as(f64, 710), l.height);
}

// ------------------------------------------------------------ bidi tests

/// A line as a reader sees it: its text fragments by x, each
/// right-to-left one reversed by code point (FixedFonts' cells are all
/// one width, so only the order shows).
fn visualLine(l: *const Layout, b: *const Box, line: usize, buf: []u8) []const u8 {
    const ln = b.lines.items[line];
    var idx: [64]u32 = undefined;
    var n: usize = 0;
    var k: u32 = 0;
    while (k < ln.frag_count) : (k += 1) {
        const f = l.fragments.get(ln.first_frag + k);
        if (f.kind != .text and f.kind != .marker) continue;
        idx[n] = ln.first_frag + k;
        n += 1;
    }
    sorted.stable(u32, idx[0..n], l, struct {
        fn lt(lay: *const Layout, x: u32, y: u32) bool {
            return lay.fragments.get(x).x < lay.fragments.get(y).x;
        }
    }.lt);
    var o: usize = 0;
    for (idx[0..n]) |fi| {
        const f = l.fragments.get(fi);
        if (f.level & 1 == 0) {
            @memcpy(buf[o..][0..f.text.len], f.text);
            o += f.text.len;
            continue;
        }
        var i = f.text.len;
        while (i > 0) {
            var s = i - 1;
            while (s > 0 and f.text[s] & 0xc0 == 0x80) s -= 1;
            const cp = std.unicode.utf8Decode(f.text[s..i]) catch '?';
            const m = bidi.displayCodepoint(cp, f.level);
            o += std.unicode.utf8Encode(m, buf[o..]) catch 0;
            i = s;
        }
    }
    return buf[0..o];
}

fn fragOf(l: *const Layout, text: []const u8) *const Fragment {
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .text and std.mem.eql(u8, f.text, text)) return f;
    }
    unreachable;
}

fn lineRight(l: *const Layout, b: *const Box, line: usize) f64 {
    const ln = b.lines.items[line];
    var right: f64 = 0;
    for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .text) right = @max(right, f.x + f.w);
    }
    return right;
}

fn lineLeft(l: *const Layout, b: *const Box, line: usize) f64 {
    const ln = b.lines.items[line];
    var left: f64 = 1e9;
    for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .text) left = @min(left, f.x);
    }
    return left;
}

test "layout: bidi — Hebrew in English and English in Hebrew read in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    // Cells are 8 px at 16 px.
    const l = try layoutText(a, "<body style='margin:0'><p id=a style='margin:0'>abc אבג דהו def</p><p id=b style='margin:0;direction:rtl'>abc אבג def</p><p id=c style='margin:0'>אבג 123 דהו</p>", 400);
    try std.testing.expectEqualStrings("abc והד גבא def", visualLine(l, boxOf(l, l.doc, "#a"), 0, &buf));
    // The Hebrew words swap places and each reads right to left.
    try std.testing.expectEqual(@as(f64, 32), fragOf(l, "דהו").x);
    try std.testing.expectEqual(@as(f64, 64), fragOf(l, "אבג").x);
    try std.testing.expectEqual(@as(u8, 1), fragOf(l, "אבג").level);
    // A right-to-left paragraph: English words at level 2, the line set
    // from the right (11 cells, 88 px).
    const b = boxOf(l, l.doc, "#b");
    try std.testing.expectEqualStrings("def גבא abc", visualLine(l, b, 0, &buf));
    try std.testing.expectEqual(@as(f64, 400), lineRight(l, b, 0));
    try std.testing.expectEqual(@as(f64, 312), lineLeft(l, b, 0));
    // Numbers keep their order inside right-to-left text.
    try std.testing.expectEqualStrings("והד 123 גבא", visualLine(l, boxOf(l, l.doc, "#c"), 0, &buf));
}

test "layout: bidi — brackets mirror, words cut at a level change stay one word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    const l = try layoutText(a, "<body style='margin:0'><p id=a style='margin:0;direction:rtl'>אבג (abc) דהו</p><p id=b style='margin:0;width:48px'>abcאבג def</p>", 400);
    // "(abc)" in a right-to-left paragraph: the brackets are level 1,
    // drawn mirrored, so it reads "(abc)" between the Hebrew words.
    try std.testing.expectEqualStrings("והד (abc) גבא", visualLine(l, boxOf(l, l.doc, "#a"), 0, &buf));
    // "abcאבג" is two fragments (two levels) but no break between them:
    // too wide for 48 px, it overflows rather than wrapping inside.
    const b = boxOf(l, l.doc, "#b");
    try std.testing.expectEqual(@as(usize, 2), b.lines.items.len);
    try std.testing.expectEqualStrings("abcגבא", visualLine(l, b, 0, &buf));
}

test "layout: bidi — an inline box split by reordering has a piece each side" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    // אבג <span>דהו abc</span>: the span's Hebrew joins the run before
    // it, read right to left, and its English stays at the end.
    const l = try layoutText(a, "<body style='margin:0'><p id=a style='margin:0'>אבג <span style='border-left:2px solid;border-right:3px solid'>דהו abc</span></p>", 400);
    try std.testing.expectEqualStrings("והד גבא abc", visualLine(l, boxOf(l, l.doc, "#a"), 0, &buf));
    var spans: [4]*const Fragment = undefined;
    var n: usize = 0;
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .inline_span) {
            spans[n] = f;
            n += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    sorted.stable(*const Fragment, spans[0..n], {}, struct {
        fn lt(_: void, x: *const Fragment, y: *const Fragment) bool {
            return x.x < y.x;
        }
    }.lt);
    // The left piece holds דהו, its left border (the box's start) drawn;
    // the right piece " abc" its right border.
    try std.testing.expectEqualStrings("o", spans[0].text);
    try std.testing.expectEqualStrings("c", spans[1].text);
    try std.testing.expectEqual(@as(f64, 0), spans[0].x);
    try std.testing.expectEqual(@as(f64, 2), fragOf(l, "דהו").x);
    try std.testing.expectEqual(@as(f64, 2 + 24), spans[0].x + spans[0].w);
    try std.testing.expectEqual(fragOf(l, "abc").x + 24 + 3, spans[1].x + spans[1].w);
}

test "layout: bidi — text-align start and end, the indent, trailing spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    const l = try layoutText(a, "<body style='margin:0'><p id=s style='margin:0;direction:rtl;text-align:start'>אבג</p><p id=e style='margin:0;direction:rtl;text-align:end'>אבג</p><p id=i style='margin:0;direction:rtl;text-indent:16px'>אבג</p><p id=w style='margin:0;direction:rtl;width:72px'>אבג דהו זחט טיכ</p>", 400);
    try std.testing.expectEqual(@as(f64, 376), lineLeft(l, boxOf(l, l.doc, "#s"), 0));
    try std.testing.expectEqual(@as(f64, 0), lineLeft(l, boxOf(l, l.doc, "#e"), 0));
    try std.testing.expectEqual(@as(f64, 360), lineLeft(l, boxOf(l, l.doc, "#i"), 0));
    // Wrapped right to left: each line flush right, its first word
    // rightmost, the space at the break gone from the line's end.
    const w = boxOf(l, l.doc, "#w");
    try std.testing.expectEqual(@as(usize, 2), w.lines.items.len);
    try std.testing.expectEqualStrings("והד גבא", visualLine(l, w, 0, &buf));
    try std.testing.expectEqualStrings("כיט טחז", visualLine(l, w, 1, &buf));
    try std.testing.expectEqual(@as(f64, 72), lineRight(l, w, 0));
    try std.testing.expectEqual(@as(f64, 72), lineRight(l, w, 1));
}

test "layout: bidi — an ordered list right to left has its markers at the right" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'><ol style='direction:rtl;margin:0;padding:0 40px 0 0'><li id=a>אבג</li></ol>", 400);
    const li = boxOf(l, l.doc, "#a");
    var marker: ?*const Fragment = null;
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .marker) marker = f;
    }
    try std.testing.expectEqualStrings(" .1", marker.?.text);
    try std.testing.expectEqual(li.contentX() + li.contentW(), marker.?.x);
}

test "layout: bidi — dir, dir=auto, bdi, bdo and isolates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    const l = try layoutText(a, "<body style='margin:0'>" ++
        // dir=rtl on the block: a right-to-left paragraph.
        "<p id=d dir=rtl style='margin:0'>abc אבג</p>" ++
        // dir=auto: the first strong character decides (Hebrew here).
        "<p id=u dir=auto style='margin:0'>אבג abc</p>" ++
        // bdo dir=rtl: everything inside drawn right to left, letters too.
        "<p id=o style='margin:0'>x <bdo dir=rtl>abc</bdo> y</p>" ++
        // An isolate: the user name in Hebrew does not pull the number
        // after it into its run ("אבג - 3" without bdi reads "3 - גבא").
        "<p id=i style='margin:0'><bdi>אבג</bdi> - 3</p><p id=n style='margin:0'>אבג - 3</p>" ++
        "</body>", 400);
    const d = boxOf(l, l.doc, "#d");
    try std.testing.expectEqual(style.Direction.rtl, d.style.direction);
    try std.testing.expectEqualStrings("גבא abc", visualLine(l, d, 0, &buf));
    try std.testing.expectEqual(@as(f64, 400), lineRight(l, d, 0));
    const u = boxOf(l, l.doc, "#u");
    try std.testing.expectEqual(style.Direction.rtl, u.style.direction);
    try std.testing.expectEqualStrings("abc גבא", visualLine(l, u, 0, &buf));
    try std.testing.expectEqualStrings("x cba y", visualLine(l, boxOf(l, l.doc, "#o"), 0, &buf));
    try std.testing.expectEqualStrings("גבא - 3", visualLine(l, boxOf(l, l.doc, "#i"), 0, &buf));
    try std.testing.expectEqualStrings("3 - גבא", visualLine(l, boxOf(l, l.doc, "#n"), 0, &buf));
}

test "layout: bidi — logical properties and floats follow the direction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'>" ++
        "<div dir=rtl><div id=m style='margin-inline-start:30px;padding-inline-end:5px;border-inline-start:2px solid'>x</div>" ++
        "<div id=f style='float:inline-start;width:50px;height:10px'></div></div>" ++
        "<div><div id=l style='margin-inline-start:30px'>x</div><div id=g style='float:inline-start;width:50px;height:10px'></div></div>" ++
        // A physical declaration later in the cascade wins over the logical one on its side.
        "<div dir=rtl><div id=w style='margin-inline-start:30px;margin-right:7px'>x</div></div>" ++
        // A right-to-left list indents on the right (the UA sheet's padding-inline-start).
        "<ul dir=rtl id=ul><li>x</li></ul>" ++
        "</body>", 400);
    const m = boxOf(l, l.doc, "#m");
    try std.testing.expectEqual(@as(f64, 30), m.margin[1]);
    try std.testing.expectEqual(@as(f64, 0), m.margin[3]);
    try std.testing.expectEqual(@as(f64, 5), m.padding[3]);
    try std.testing.expectEqual(@as(f64, 2), m.border[1]);
    try std.testing.expectEqual(@as(f64, 350), boxOf(l, l.doc, "#f").x);
    try std.testing.expectEqual(@as(f64, 30), boxOf(l, l.doc, "#l").margin[3]);
    try std.testing.expectEqual(@as(f64, 0), boxOf(l, l.doc, "#g").x);
    try std.testing.expectEqual(@as(f64, 7), boxOf(l, l.doc, "#w").margin[1]);
    const ul = boxOf(l, l.doc, "#ul");
    try std.testing.expectEqual(@as(f64, 40), ul.padding[1]);
    try std.testing.expectEqual(@as(f64, 0), ul.padding[3]);
}

test "layout: rtl blocks — over-constrained margins, tables, flex, grid and columns from the right" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<body style='margin:0'>" ++
        // Width and both margins given: the left margin gives in rtl.
        "<div dir=rtl><div id=m style='width:100px;margin:0 10px'></div></div>" ++
        "<div><div id=n style='width:100px;margin:0 10px'></div></div>" ++
        "<table dir=rtl style='border-spacing:0;width:200px'><tr><td id=t1 style='width:50px;padding:0'>a</td><td id=t2 style='padding:0'>b</td></tr></table>" ++
        "<div dir=rtl style='display:flex'><div id=f1 style='width:50px'>a</div><div id=f2 style='width:60px'>b</div></div>" ++
        "<div dir=rtl style='display:flex;flex-direction:column;align-items:flex-start'><div id=c1 style='width:50px'>a</div></div>" ++
        "<div dir=rtl style='display:grid;grid-template-columns:50px 70px'><div id=g1>a</div><div id=g2>b</div></div>" ++
        "<div dir=rtl style='columns:2;column-gap:0;width:400px'><p id=p1 style='margin:0;height:20px'>a</p><p id=p2 style='margin:0;height:20px'>b</p></div>" ++
        "</body>", 400);
    const m = boxOf(l, l.doc, "#m");
    try std.testing.expectEqual(@as(f64, 290), m.x);
    try std.testing.expectEqual(@as(f64, 10), boxOf(l, l.doc, "#n").x);
    // The first cell at the table's right, the second at its left.
    const t1 = boxOf(l, l.doc, "#t1");
    try std.testing.expectApproxEqAbs(@as(f64, 200), t1.x + t1.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0), boxOf(l, l.doc, "#t2").x, 0.001);
    try std.testing.expectEqual(@as(f64, 350), boxOf(l, l.doc, "#f1").x);
    try std.testing.expectEqual(@as(f64, 290), boxOf(l, l.doc, "#f2").x);
    try std.testing.expectEqual(@as(f64, 350), boxOf(l, l.doc, "#c1").x);
    try std.testing.expectEqual(@as(f64, 350), boxOf(l, l.doc, "#g1").x);
    try std.testing.expectEqual(@as(f64, 280), boxOf(l, l.doc, "#g2").x);
    const p1 = boxOf(l, l.doc, "#p1");
    const p2 = boxOf(l, l.doc, "#p2");
    try std.testing.expectEqual(@as(f64, 200), p1.x);
    try std.testing.expectEqual(@as(f64, 0), p2.x);
    try std.testing.expectEqual(p1.y, p2.y);
}

// Reddit's gallery (2026-12-18): each slide's absolutely placed
// backdrop, inside the slides' `overflow: hidden` list, made the
// document a slide taller per slide (moss 1151 px for Chrome's 700). An
// absolute box an overflow box clips makes the document no taller; one
// that escapes the clip (its containing block outside it) still does.
test "layout: a clipped absolute box makes the document no taller" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const clipped = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='overflow:hidden;height:100px'><div style='position:relative;height:100px'><div style='position:absolute;top:0;height:900px;width:10px'></div></div></div>", 400);
    try std.testing.expectEqual(@as(f64, 300), clipped.height);
    const escapes = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='position:relative'><div style='overflow:hidden;height:100px'><div style='position:absolute;top:0;height:900px;width:10px'></div></div></div>", 400);
    try std.testing.expectEqual(@as(f64, 900), escapes.height);
    // Clipped only across (`overflow-x: clip`): the height still counts.
    const across = try layoutText(a, "<!DOCTYPE html><body style='margin:0'><div style='overflow-x:clip;height:100px'><div style='position:relative;height:100px'><div style='position:absolute;top:0;height:900px;width:10px'></div></div></div>", 400);
    try std.testing.expectEqual(@as(f64, 900), across.height);
}

// A carousel's track (2026-12-18): a flex row of full-width slides in
// an `overflow-x: auto` box with `scroll-snap-type: x mandatory`. Its
// scrollable width is the slides', a programmatic scroll comes to rest
// at a slide's start, a wheel step goes on to the next one, and a box
// that is only `overflow: hidden` is a scroll container for scripts but
// not for the user; `clip` is not one at all.
test "layout: a horizontal scroller's extent, and where it snaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutText(a, "<!DOCTYPE html><body style='margin:0'>" ++
        "<div id=t style='display:flex;overflow-x:auto;scroll-snap-type:x mandatory;width:300px;height:50px'>" ++
        "<div style='flex:0 0 100%;scroll-snap-align:start'></div><div style='flex:0 0 100%;scroll-snap-align:start'></div><div style='flex:0 0 100%;scroll-snap-align:center'></div></div>" ++
        "<div id=p style='display:flex;overflow-x:auto;scroll-snap-type:x proximity;width:300px;height:50px'><div style='flex:0 0 200px;scroll-snap-align:start'></div><div style='flex:0 0 200px;scroll-snap-align:start'></div></div>" ++
        "<div id=h style='overflow:hidden;width:100px'></div><div id=c style='overflow-x:clip;width:100px'></div>", 400);
    const t = boxOf(l, l.doc, "#t");
    const tid = boxIdOf(l, t);
    try std.testing.expectEqual(@as(f64, 900), scrollExtentX(l, tid));
    try std.testing.expectEqual(@as(f64, 600), scrollMaxX(l, tid));
    // The nearest slide's start; a centre-aligned last slide at its centre
    // (clamped to what scrolls).
    try std.testing.expectEqual(@as(f64, 0), snapScroll(l, tid, 0, 0, 130, 0));
    try std.testing.expectEqual(@as(f64, 300), snapScroll(l, tid, 0, 0, 170, 0));
    try std.testing.expectEqual(@as(f64, 600), snapScroll(l, tid, 0, 300, 520, 0));
    // A step forward from a slide goes to the next, however small.
    try std.testing.expectEqual(@as(f64, 300), snapScroll(l, tid, 0, 0, 40, 40));
    try std.testing.expectEqual(@as(f64, 0), snapScroll(l, tid, 0, 300, 260, -40));
    // Not on the other axis.
    try std.testing.expectEqual(@as(f64, 17), snapScroll(l, tid, 1, 0, 17, 0));
    // Proximity: only within a third of the snapport.
    const p = boxIdOf(l, boxOf(l, l.doc, "#p"));
    try std.testing.expectEqual(@as(f64, 100), snapScroll(l, p, 0, 0, 100, 0));
    try std.testing.expectEqual(@as(f64, 0), snapScroll(l, p, 0, 0, 30, 0));
    try std.testing.expect(scrollsOn(boxOf(l, l.doc, "#h"), 0, false));
    try std.testing.expect(!scrollsOn(boxOf(l, l.doc, "#h"), 0, true));
    try std.testing.expect(!scrollsOn(boxOf(l, l.doc, "#c"), 0, false));
    try std.testing.expect(scrollsOn(t, 0, true));
}

fn boxIdOf(l: *const Layout, b: *const Box) BoxId {
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == b.node and l.boxes.get(i).kind == b.kind) return @intCast(i);
    unreachable;
}
