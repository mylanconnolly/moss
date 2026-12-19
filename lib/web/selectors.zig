//! CSS selectors over the DOM: Selectors Level 3 and the useful part of
//! Level 4 — type, universal, id, class, attribute selectors with every
//! operator and the `i` flag, the structural pseudo-classes (`:root`,
//! `:empty`, `:first-child` and kin, `:nth-child(An+B [of S])` and kin),
//! `:not()`, `:is()`, `:where()`, `:has()`, and the four combinators. A
//! selector list is parsed once into a small tree and matched against
//! elements right to left, as engines do. The same matcher serves
//! `html-select` in the shell today and the cascade later, so nothing
//! here knows about style.
//!
//! Not built: namespaces, `:lang()`, the link and user-action
//! pseudo-classes (`:hover`, `:focus`, …: no user yet), pseudo-elements
//! other than `::before` and `::after` (matched apart: `matchesOneAs`),
//! `:nth-col()`. An unknown pseudo-class fails the parse rather than
//! silently matching nothing.
const std = @import("std");
const dom = @import("dom.zig");

pub const Error = error{ OutOfMemory, Invalid };

const Document = dom.Document;
const NodeId = dom.NodeId;

/// The scoping root of the query being matched (`querySelector`,
/// `matches`, `closest` on an element set it around the match; the
/// page domain runs one match at a time), or null: `:scope` is then
/// `:root`.
pub var scope_element: ?NodeId = null;

pub const AttrOp = enum { exists, eq, includes, dash, prefix, suffix, substring };

pub const Nth = struct { a: i32, b: i32 };

pub const Pseudo = union(enum) {
    root,
    /// `:scope` (Selectors 4 §14.3): the element a script's query was
    /// made on (`scope_element`), else `:root`, as in a style sheet.
    scope,
    empty,
    first_child,
    last_child,
    only_child,
    first_of_type,
    last_of_type,
    only_of_type,
    nth_child: Nth,
    nth_last_child: Nth,
    nth_of_type: Nth,
    nth_last_of_type: Nth,
    not: []const Complex,
    is: []const Complex,
    /// `:where()`: `:is()` with no specificity.
    where: []const Complex,
    has: []const Complex,
    checked,
    disabled,
    enabled,
    link,
    /// The pointer is over the element or a descendant (`Document.hovered`).
    hover,
    /// The element or a descendant is pressed (`Document.active`).
    active,
    /// The element is focused (`:focus`, `:focus-visible`), or holds the
    /// focus (`:focus-within`).
    focus,
    focus_within,
    /// A state no static match has (`:visited`, `:target`…), or a
    /// pseudo-element whose boxes are not built (`::marker`,
    /// `::first-line`…): parsed so the rest of a selector list stands,
    /// matched by nothing.
    never,
    /// `::before` / `::after`: the subject is not the element but the
    /// box generated inside it. An element never matches one
    /// (`matchesOne`); the cascade asks `matchesOneAs` for the
    /// generated box's style.
    before,
    after,
    /// `::placeholder` (CSS Pseudo-Elements 4 §4.2): an empty field's
    /// placeholder text. Like the two above, matched for the element
    /// (`matchesOneAs`); the cascade keeps its colour on the element.
    placeholder,
    required,
    optional,
    read_write,
    read_only,
    placeholder_shown,
    popover_open,
    lang: []const u8,
    /// `:defined` (Selectors 4 §14.3, HTML §4.13): not a custom element
    /// waiting for its definition (`dom.isDefined`).
    defined,
    /// CSS Scoping §3.2: `:host` (null) and `:host(<compound>)` match the
    /// shadow host from its own shadow tree's style (`match_host`);
    /// `:host-context(<compound>)` the host when it or an ancestor
    /// across shadow boundaries matches.
    host: ?[]const Complex,
    host_context: []const Complex,
    /// `::slotted(<compound>)` (§3.3): an element assigned to a slot of
    /// the sheet's shadow tree; the rest of its compound, and those to
    /// its left, are matched against the slot (`matchesSlotted`).
    slotted: []const Complex,
};

/// The shadow host whose tree's style is being matched (null for a
/// document's sheets): `:host` matches it, a combinator climbs from the
/// top of its shadow tree to it, and as the host it is featureless —
/// only `:host` and its kin can match it (CSS Scoping §3.1). Set by the
/// cascade around each match.
pub var match_host: ?NodeId = null;

pub const Simple = union(enum) {
    universal,
    type: []const u8,
    id: []const u8,
    class: []const u8,
    attr: struct { name: []const u8, op: AttrOp, value: []const u8, insensitive: bool },
    pseudo: Pseudo,
};

pub const Combinator = enum { descendant, child, next_sibling, subsequent_sibling };

/// A compound selector and the combinator that joins it to the one on
/// its left (null for the leftmost).
pub const Compound = struct {
    simples: []const Simple,
    combinator: ?Combinator,
};

/// A complex selector: compounds left to right.
pub const Complex = struct {
    compounds: []const Compound,
    /// Set when the selector is relative (inside `:has()`): the first
    /// compound is matched against the anchor's descendants (or children,
    /// siblings) rather than anywhere.
    relative: ?Combinator = null,
};

/// Deep copies into `a`, for a selector that must outlive its parse.
pub fn cloneComplex(a: std.mem.Allocator, c: Complex) std.mem.Allocator.Error!Complex {
    const compounds = try a.alloc(Compound, c.compounds.len);
    for (c.compounds, 0..) |cp, i| {
        const simples = try a.alloc(Simple, cp.simples.len);
        for (cp.simples, 0..) |sm, j| simples[j] = try cloneSimple(a, sm);
        compounds[i] = .{ .simples = simples, .combinator = cp.combinator };
    }
    return .{ .compounds = compounds, .relative = c.relative };
}

fn cloneComplexes(a: std.mem.Allocator, list: []const Complex) std.mem.Allocator.Error![]const Complex {
    const out = try a.alloc(Complex, list.len);
    for (list, 0..) |c, i| out[i] = try cloneComplex(a, c);
    return out;
}

fn cloneSimple(a: std.mem.Allocator, sm: Simple) std.mem.Allocator.Error!Simple {
    return switch (sm) {
        .universal => .universal,
        .type => |t| .{ .type = try a.dupe(u8, t) },
        .id => |t| .{ .id = try a.dupe(u8, t) },
        .class => |t| .{ .class = try a.dupe(u8, t) },
        .attr => |at| .{ .attr = .{ .name = try a.dupe(u8, at.name), .op = at.op, .value = try a.dupe(u8, at.value), .insensitive = at.insensitive } },
        .pseudo => |ps| .{ .pseudo = switch (ps) {
            .not => |l| .{ .not = try cloneComplexes(a, l) },
            .is => |l| .{ .is = try cloneComplexes(a, l) },
            .where => |l| .{ .where = try cloneComplexes(a, l) },
            .has => |l| .{ .has = try cloneComplexes(a, l) },
            .lang => |t| .{ .lang = try a.dupe(u8, t) },
            .host => |l| .{ .host = if (l) |x| try cloneComplexes(a, x) else null },
            .host_context => |l| .{ .host_context = try cloneComplexes(a, l) },
            .slotted => |l| .{ .slotted = try cloneComplexes(a, l) },
            else => ps,
        } },
    };
}

pub const Selector = struct {
    list: []const Complex,

    pub fn parse(a: std.mem.Allocator, text: []const u8) Error!Selector {
        var p: Parser = .{ .a = a, .s = text };
        const list = try p.parseList(false);
        p.skipWs();
        if (p.pos != p.s.len) return error.Invalid;
        return .{ .list = list };
    }

    /// Does `id` match any selector in the list?
    pub fn matches(sel: *const Selector, doc: *const Document, id: NodeId) bool {
        if (doc.get(id).kind != .element) return false;
        for (sel.list) |c| if (matchComplex(doc, id, c, null)) return true;
        return false;
    }

    /// Every matching element under `root` in document order (root
    /// itself excluded), into `out`.
    pub fn queryAll(sel: *const Selector, doc: *const Document, root: NodeId, a: std.mem.Allocator, out: *std.ArrayList(NodeId)) Error!void {
        var w = doc.walk(root);
        while (w.next()) |id| if (sel.matches(doc, id)) try out.append(a, id);
    }

    /// Does `id` match this one complex selector of the list?
    pub fn matchesOne(doc: *const Document, id: NodeId, c: Complex) bool {
        if (doc.get(id).kind != .element) return false;
        return matchComplex(doc, id, c, null);
    }

    /// Does this complex selector select `id`'s `pe` box (`::before` or
    /// `::after`)? Its subject compound must name that pseudo-element;
    /// the rest of the compound, and the compounds to its left, are
    /// matched against the originating element.
    pub fn matchesOneAs(doc: *const Document, id: NodeId, c: Complex, pe: PseudoElement) bool {
        if (doc.get(id).kind != .element) return false;
        if (pseudoElementOf(c) != pe) return false;
        return matchFromAs(doc, id, c, c.compounds.len - 1, null, true);
    }

    pub fn queryFirst(sel: *const Selector, doc: *const Document, root: NodeId) ?NodeId {
        var w = doc.walk(root);
        while (w.next()) |id| if (sel.matches(doc, id)) return id;
        return null;
    }
};

// -------------------------------------------------------------- matching

/// The generated boxes a selector can style.
pub const PseudoElement = enum { before, after, placeholder };

/// The pseudo-element a complex selector's subject names, if one of
/// those this engine generates boxes for.
pub fn pseudoElementOf(c: Complex) ?PseudoElement {
    if (c.compounds.len == 0) return null;
    for (c.compounds[c.compounds.len - 1].simples) |sm| if (sm == .pseudo) switch (sm.pseudo) {
        .before => return .before,
        .after => return .after,
        .placeholder => return .placeholder,
        else => {},
    };
    return null;
}

/// Match right to left: the rightmost compound against `id`, then walk
/// the combinators leftward. `anchor` bounds a relative selector.
fn matchComplex(doc: *const Document, id: NodeId, c: Complex, anchor: ?NodeId) bool {
    return matchFrom(doc, id, c, c.compounds.len - 1, anchor);
}

fn matchFrom(doc: *const Document, id: NodeId, c: Complex, index: usize, anchor: ?NodeId) bool {
    return matchFromAs(doc, id, c, index, anchor, false);
}

/// `matchFrom`, with the subject's pseudo-element simples taken as met
/// when `as_pseudo` (they say which box, not which element).
fn matchFromAs(doc: *const Document, id: NodeId, c: Complex, index: usize, anchor: ?NodeId, as_pseudo: bool) bool {
    const comp = c.compounds[index];
    if (as_pseudo) {
        for (comp.simples) |sm| {
            if (sm == .pseudo and (sm.pseudo == .before or sm.pseudo == .after or sm.pseudo == .placeholder or sm.pseudo == .slotted)) continue;
            if (!matchSimple(doc, id, sm)) return false;
        }
    } else if (!matchCompound(doc, id, comp.simples)) return false;
    if (index == 0) {
        // The leftmost compound of a relative selector must sit in the
        // right relation to the anchor.
        const rel = c.relative orelse return true;
        const an = anchor orelse return true;
        return switch (rel) {
            .descendant => isAncestor(doc, an, id),
            .child => doc.get(id).parent == an,
            .next_sibling => prevElement(doc, id) == an,
            .subsequent_sibling => blk: {
                var s = prevElement(doc, id);
                while (s) |sid| : (s = prevElement(doc, sid)) if (sid == an) break :blk true;
                break :blk false;
            },
        };
    }
    switch (comp.combinator.?) {
        .descendant => {
            var p = scopedParent(doc, id);
            while (p) |pid| : (p = scopedParent(doc, pid)) {
                if (doc.get(pid).kind != .element) break;
                if (anchor != null and pid == anchor.? and c.relative == .descendant) {
                    // An anchor is never part of its own relative match.
                    break;
                }
                if (matchFrom(doc, pid, c, index - 1, anchor)) return true;
            }
            return false;
        },
        .child => {
            const p = scopedParent(doc, id) orelse return false;
            if (doc.get(p).kind != .element) return false;
            return matchFrom(doc, p, c, index - 1, anchor);
        },
        .next_sibling => {
            const s = prevElement(doc, id) orelse return false;
            return matchFrom(doc, s, c, index - 1, anchor);
        },
        .subsequent_sibling => {
            var s = prevElement(doc, id);
            while (s) |sid| : (s = prevElement(doc, sid)) if (matchFrom(doc, sid, c, index - 1, anchor)) return true;
            return false;
        },
    }
}

/// The parent a combinator climbs to: the node tree's, and from the top
/// of the matched shadow tree its host (featureless there).
fn scopedParent(doc: *const Document, id: NodeId) ?NodeId {
    const p = doc.get(id).parent orelse return null;
    const pn = doc.get(p);
    if (pn.kind == .fragment) if (pn.shadow) |host| if (match_host != null and match_host.? == host) return host;
    return p;
}

fn isAncestor(doc: *const Document, anc: NodeId, id: NodeId) bool {
    var p = doc.get(id).parent;
    while (p) |pid| : (p = doc.get(pid).parent) if (pid == anc) return true;
    return false;
}

fn prevElement(doc: *const Document, id: NodeId) ?NodeId {
    var s = doc.get(id).prev;
    while (s) |sid| : (s = doc.get(sid).prev) if (doc.get(sid).kind == .element) return sid;
    return null;
}

fn nextElement(doc: *const Document, id: NodeId) ?NodeId {
    var s = doc.get(id).next;
    while (s) |sid| : (s = doc.get(sid).next) if (doc.get(sid).kind == .element) return sid;
    return null;
}

fn matchCompound(doc: *const Document, id: NodeId, simples: []const Simple) bool {
    // The host, from its own tree's style, is featureless: only `:host`
    // (and kin) can match it, and a compound must name one.
    if (match_host != null and match_host.? == id) {
        var named = false;
        for (simples) |s| {
            if (s != .pseudo) return false;
            switch (s.pseudo) {
                .host, .host_context => named = true,
                .is, .where, .not => {},
                else => return false,
            }
        }
        if (!named) return false;
    }
    for (simples) |s| if (!matchSimple(doc, id, s)) return false;
    return true;
}

/// `::slotted()` (CSS Scoping §3.3): does this complex selector, from
/// the sheet of the shadow tree whose host is `match_host`, select
/// `id`, assigned to `slot`? The argument is matched against the
/// element (as an element of its own tree), the rest against the slot.
pub fn matchesSlotted(doc: *const Document, id: NodeId, slot: NodeId, c: Complex) bool {
    if (c.compounds.len == 0) return false;
    const last = c.compounds[c.compounds.len - 1];
    var arg: ?[]const Complex = null;
    for (last.simples) |sm| if (sm == .pseudo and sm.pseudo == .slotted) {
        arg = sm.pseudo.slotted;
    };
    const list = arg orelse return false;
    const saved = match_host;
    match_host = null;
    const hit = for (list) |inner| {
        if (matchComplex(doc, id, inner, null)) break true;
    } else false;
    match_host = saved;
    if (!hit) return false;
    return matchFromAs(doc, slot, c, c.compounds.len - 1, null, true);
}

/// Whether a complex selector's subject is `::slotted()`.
pub fn isSlotted(c: Complex) bool {
    if (c.compounds.len == 0) return false;
    for (c.compounds[c.compounds.len - 1].simples) |sm| if (sm == .pseudo and sm.pseudo == .slotted) return true;
    return false;
}

/// Whether a complex selector's subject is the host (`:host…`).
pub fn isHostSubject(c: Complex) bool {
    if (c.compounds.len == 0) return false;
    for (c.compounds[c.compounds.len - 1].simples) |sm| if (sm == .pseudo) switch (sm.pseudo) {
        .host, .host_context => return true,
        else => {},
    };
    return false;
}

fn matchSimple(doc: *const Document, id: NodeId, s: Simple) bool {
    const n = doc.get(id);
    switch (s) {
        .universal => return true,
        // HTML element names are matched case-insensitively (they are
        // lowercased in the tree; the selector may not be); foreign ones
        // exactly.
        .type => |t| return if (n.namespace == .html) std.ascii.eqlIgnoreCase(n.name, t) else std.mem.eql(u8, n.name, t),
        .id => |v| return if (doc.getAttr(id, "id")) |have| std.mem.eql(u8, have, v) else false,
        .class => |v| return hasClass(doc.getAttr(id, "class") orelse return false, v),
        .attr => |at| {
            const have = attrValue(doc, id, at.name) orelse return false;
            const ci = at.insensitive;
            return switch (at.op) {
                .exists => true,
                .eq => strEq(ci, have, at.value),
                .includes => blk: {
                    if (at.value.len == 0) break :blk false;
                    var it = std.mem.tokenizeAny(u8, have, " \t\n\r\x0c");
                    while (it.next()) |w| if (strEq(ci, w, at.value)) break :blk true;
                    break :blk false;
                },
                .dash => strEq(ci, have, at.value) or (have.len > at.value.len and have[at.value.len] == '-' and strEq(ci, have[0..at.value.len], at.value)),
                .prefix => at.value.len > 0 and have.len >= at.value.len and strEq(ci, have[0..at.value.len], at.value),
                .suffix => at.value.len > 0 and have.len >= at.value.len and strEq(ci, have[have.len - at.value.len ..], at.value),
                .substring => at.value.len > 0 and (if (at.insensitive) std.ascii.indexOfIgnoreCase(have, at.value) != null else containsPlain(have, at.value)),
            };
        },
        .pseudo => |ps| return matchPseudo(doc, id, ps),
    }
}

fn strEq(insensitive: bool, x: []const u8, y: []const u8) bool {
    return if (insensitive) std.ascii.eqlIgnoreCase(x, y) else std.mem.eql(u8, x, y);
}

/// Attribute names on HTML elements are case-insensitive.
fn attrValue(doc: *const Document, id: NodeId, name: []const u8) ?[]const u8 {
    const n = doc.get(id);
    for (n.attrs.items) |at| {
        const same = if (n.namespace == .html) std.ascii.eqlIgnoreCase(at.name, name) else std.mem.eql(u8, at.name, name);
        if (same) return at.value;
    }
    return null;
}

fn matchPseudo(doc: *const Document, id: NodeId, ps: Pseudo) bool {
    const n = doc.get(id);
    switch (ps) {
        .root => return if (n.parent) |p| doc.get(p).kind == .document else false,
        .scope => return if (scope_element) |s| s == id else if (n.parent) |p| doc.get(p).kind == .document else false,
        .empty => {
            var c = n.first_child;
            while (c) |cid| : (c = doc.get(cid).next) {
                const cn = doc.get(cid);
                if (cn.kind == .element) return false;
                if (cn.kind == .text and cn.text.items.len > 0) return false;
            }
            return true;
        },
        .first_child => return prevElement(doc, id) == null and parentIsElement(doc, id),
        .last_child => return nextElement(doc, id) == null and parentIsElement(doc, id),
        .only_child => return prevElement(doc, id) == null and nextElement(doc, id) == null and parentIsElement(doc, id),
        .first_of_type => return prevOfType(doc, id) == null and parentIsElement(doc, id),
        .last_of_type => return nextOfType(doc, id) == null and parentIsElement(doc, id),
        .only_of_type => return prevOfType(doc, id) == null and nextOfType(doc, id) == null and parentIsElement(doc, id),
        .nth_child => |nth| return parentIsElement(doc, id) and nthMatches(nth, countBefore(doc, id, false) + 1),
        .nth_last_child => |nth| return parentIsElement(doc, id) and nthMatches(nth, countAfter(doc, id, false) + 1),
        .nth_of_type => |nth| return parentIsElement(doc, id) and nthMatches(nth, countBefore(doc, id, true) + 1),
        .nth_last_of_type => |nth| return parentIsElement(doc, id) and nthMatches(nth, countAfter(doc, id, true) + 1),
        .not => |list| {
            for (list) |c| if (matchComplex(doc, id, c, null)) return false;
            return true;
        },
        .is, .where => |list| {
            for (list) |c| if (matchComplex(doc, id, c, null)) return true;
            return false;
        },
        .has => |list| {
            // Any element under (or beside) this one that the relative
            // selector reaches from it.
            for (list) |c| {
                if (c.relative == .next_sibling or c.relative == .subsequent_sibling) {
                    var s = nextElement(doc, id);
                    while (s) |sid| : (s = nextElement(doc, sid)) {
                        var w = doc.walk(sid);
                        if (matchComplex(doc, sid, c, id)) return true;
                        while (w.next()) |d| if (matchComplex(doc, d, c, id)) return true;
                    }
                } else {
                    var w = doc.walk(id);
                    while (w.next()) |d| if (matchComplex(doc, d, c, id)) return true;
                }
            }
            return false;
        },
        .checked => {
            // A checkbox or radio that is checked (its state, not only its
            // attribute), or a selected option.
            if (std.mem.eql(u8, n.name, "option")) return attrValue(doc, id, "selected") != null;
            if (!std.mem.eql(u8, n.name, "input")) return false;
            const t = attrValue(doc, id, "type") orelse return false;
            if (!(std.ascii.eqlIgnoreCase(t, "checkbox") or std.ascii.eqlIgnoreCase(t, "radio"))) return false;
            return doc.isChecked(id);
        },
        .disabled => return attrValue(doc, id, "disabled") != null,
        .enabled => return attrValue(doc, id, "disabled") == null and (std.mem.eql(u8, n.name, "input") or std.mem.eql(u8, n.name, "button") or std.mem.eql(u8, n.name, "select") or std.mem.eql(u8, n.name, "textarea")),
        .link => return (std.mem.eql(u8, n.name, "a") or std.mem.eql(u8, n.name, "area")) and attrValue(doc, id, "href") != null,
        .hover => return inChain(doc, doc.hovered, id),
        .active => return inChain(doc, doc.active, id),
        .focus => return doc.focused == id,
        .focus_within => return inChain(doc, doc.focused, id),
        .never, .before, .after, .placeholder => return false,
        .required => return isFormField(n.name) and attrValue(doc, id, "required") != null,
        .optional => return isFormField(n.name) and attrValue(doc, id, "required") == null,
        .read_write => return isEditable(doc, id),
        .read_only => return !isEditable(doc, id),
        .popover_open => return doc.get(id).flags.popover_open,
        .placeholder_shown => return isEditable(doc, id) and attrValue(doc, id, "placeholder") != null and (doc.controlValue(id) orelse @as([]const u8, "")).len == 0,
        .defined => return dom.isDefined(doc, id),
        .host => |arg| {
            const h = match_host orelse return false;
            if (h != id) return false;
            const list = arg orelse return true;
            // The argument sees the host as an element of its own tree.
            match_host = null;
            defer match_host = h;
            for (list) |c| if (matchComplex(doc, id, c, null)) return true;
            return false;
        },
        .host_context => |list| {
            const h = match_host orelse return false;
            if (h != id) return false;
            match_host = null;
            defer match_host = h;
            var q: ?NodeId = id;
            while (q) |qid| : (q = doc.shadowParent(qid)) {
                if (doc.get(qid).kind != .element) continue;
                for (list) |c| if (matchComplex(doc, qid, c, null)) return true;
            }
            return false;
        },
        .slotted => return false,
        .lang => |want| {
            // The nearest `lang` up the tree, matched as a range.
            var q: ?NodeId = id;
            while (q) |qid| : (q = doc.get(qid).parent) {
                if (doc.get(qid).kind != .element) continue;
                const have = attrValue(doc, qid, "lang") orelse continue;
                if (have.len < want.len or !std.ascii.eqlIgnoreCase(have[0..want.len], want)) return false;
                return have.len == want.len or have[want.len] == '-';
            }
            return false;
        },
    }
}

fn isFormField(name: []const u8) bool {
    return std.mem.eql(u8, name, "input") or std.mem.eql(u8, name, "select") or std.mem.eql(u8, name, "textarea");
}

/// A text field the user can type into.
fn isEditable(doc: *const Document, id: NodeId) bool {
    const n = doc.get(id);
    if (attrValue(doc, id, "readonly") != null or attrValue(doc, id, "disabled") != null) return false;
    if (std.mem.eql(u8, n.name, "textarea")) return true;
    if (!std.mem.eql(u8, n.name, "input")) return false;
    const t = attrValue(doc, id, "type") orelse return true;
    const eq = std.ascii.eqlIgnoreCase;
    return eq(t, "text") or eq(t, "search") or eq(t, "email") or eq(t, "url") or eq(t, "tel") or eq(t, "password") or eq(t, "number") or t.len == 0;
}

/// Whether a class list holds `class`: a substring search with the
/// boundaries checked (a tokenizer per test was most of a large site's
/// cascade — descendant selectors test every ancestor).
/// Whether `needle` occurs in `hay`: its first byte found, then compared
/// (`std.mem.indexOf` on a long value builds a skip table a safe build
/// fills on every call; an attribute selector's needle is short).
fn containsPlain(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > hay.len) return needle.len == 0;
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, hay, from, needle[0])) |at| {
        if (at + needle.len > hay.len) return false;
        if (std.mem.eql(u8, hay[at..][0..needle.len], needle)) return true;
        from = at + 1;
    }
    return false;
}

/// Whether the class list holds `class` as one of its tokens. A walk over
/// the tokens: `std.mem.indexOfPos` on a long list builds a 256-entry
/// skip table on its stack, which a safe build fills with 0xAA on every
/// call (10% of the memset on a feed's load, 2026-12-19).
fn hasClass(list: []const u8, class: []const u8) bool {
    if (class.len == 0 or class.len > list.len) return false;
    var i: usize = 0;
    while (i < list.len) {
        while (i < list.len and isClassSpace(list[i])) i += 1;
        const start = i;
        while (i < list.len and !isClassSpace(list[i])) i += 1;
        if (i - start == class.len and std.mem.eql(u8, list[start..i], class)) return true;
    }
    return false;
}

test "selectors: hasClass finds whole tokens only" {
    try std.testing.expect(hasClass("a bb ccc", "bb"));
    try std.testing.expect(hasClass("\tbb\n", "bb"));
    try std.testing.expect(hasClass("x  y", "y"));
    try std.testing.expect(!hasClass("abb bba", "bb"));
    try std.testing.expect(!hasClass("", "a"));
    try std.testing.expect(!hasClass("a", ""));
    try std.testing.expect(hasClass("a-very-long-class-name-that-is-long another-long-class-name-here and-more", "and-more"));
}

fn isClassSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
}

fn parentIsElement(doc: *const Document, id: NodeId) bool {
    const p = doc.get(id).parent orelse return false;
    return doc.get(p).kind == .element or doc.get(p).kind == .fragment;
}

fn sameType(doc: *const Document, x: NodeId, y: NodeId) bool {
    const a = doc.get(x);
    const b = doc.get(y);
    return a.namespace == b.namespace and std.mem.eql(u8, a.name, b.name);
}

fn prevOfType(doc: *const Document, id: NodeId) ?NodeId {
    var s = prevElement(doc, id);
    while (s) |sid| : (s = prevElement(doc, sid)) if (sameType(doc, sid, id)) return sid;
    return null;
}

fn nextOfType(doc: *const Document, id: NodeId) ?NodeId {
    var s = nextElement(doc, id);
    while (s) |sid| : (s = nextElement(doc, sid)) if (sameType(doc, sid, id)) return sid;
    return null;
}

/// Whether `id` is `from` or one of its ancestors.
fn inChain(doc: *const Document, from: ?NodeId, id: NodeId) bool {
    var cur = from;
    while (cur) |c| : (cur = doc.get(c).parent) if (c == id) return true;
    return false;
}

/// Whether a complex selector depends on the interaction state (so a
/// hover or press changes what matches).
pub fn isInteractive(c: Complex) bool {
    for (c.compounds) |comp| for (comp.simples) |sm| {
        if (sm != .pseudo) continue;
        switch (sm.pseudo) {
            .hover, .active, .focus, .focus_within => return true,
            .not, .is, .where, .has, .host_context, .slotted => |list| for (list) |inner| if (isInteractive(inner)) return true,
            .host => |l| if (l) |list| for (list) |inner| if (isInteractive(inner)) return true,
            else => {},
        }
    };
    return false;
}

/// Whether the pointer's state moving onto or off the elements in
/// `chain` (every element whose `:hover` or `:active` match changes: the
/// old and new targets and their ancestors) can change what `c`
/// matches: some compound of it that asks for `:hover` or `:active` has
/// an element in the chain that meets the rest of that compound (its
/// type, id, classes and attributes; any other pseudo-class is taken to
/// match). False is a promise; true may be wrong. Asked before a restyle
/// for a press or a hover: on Wikipedia's portal only a handful of its
/// 60 such rules can care about a given button, and none about most of
/// the page a pointer crosses (2026-12-15).
pub fn stateCouldMatch(doc: *const Document, c: Complex, chain: []const NodeId) bool {
    for (c.compounds) |comp| {
        var asks = false;
        for (comp.simples) |sm| if (sm == .pseudo) switch (sm.pseudo) {
            .hover, .active => asks = true,
            // Nested: not worth the care.
            .not, .is, .where, .has => |list| for (list) |inner| if (isInteractive(inner)) return true,
            else => {},
        };
        if (!asks) continue;
        for (chain) |id| {
            if (doc.get(id).kind != .element) continue;
            const meets = for (comp.simples) |sm| {
                if (sm == .pseudo) continue;
                if (!matchSimple(doc, id, sm)) break false;
            } else true;
            if (meets) return true;
        }
    }
    return false;
}

/// Whether `id` meets a compound's type, id, classes and attributes (its
/// pseudo-classes are taken to match): false is a promise that no state
/// makes the compound match it.
pub fn meetsCompound(doc: *const Document, id: NodeId, simples: []const Simple) bool {
    if (doc.get(id).kind != .element) return false;
    for (simples) |sm| {
        if (sm == .pseudo) continue;
        if (!matchSimple(doc, id, sm)) return false;
    }
    return true;
}

test "selectors: a press can change only rules whose state compound meets the chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try @import("html.zig").parse(a, "<div class=menu><button id=b class=btn>x</button></div><p class=other>y</p>", .{});
    var chain: std.ArrayList(NodeId) = .empty;
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| if (doc.isHtml(id, "button")) {
        var q: ?NodeId = id;
        while (q) |qq| : (q = doc.get(qq).parent) try chain.append(a, qq);
    };
    const yes = [_][]const u8{ ".btn:active", "button:hover", ".menu:hover .btn", "#b:active", ":hover", "div:active > button" };
    const no = [_][]const u8{ ".other:hover", "a:hover", ".menu .other:active", "p:active" };
    for (yes) |t| {
        const sel = try Selector.parse(a, t);
        var any = false;
        for (sel.list) |cx| any = any or stateCouldMatch(doc, cx, chain.items);
        try std.testing.expect(any);
    }
    for (no) |t| {
        const sel = try Selector.parse(a, t);
        for (sel.list) |cx| try std.testing.expect(!stateCouldMatch(doc, cx, chain.items));
    }
}

fn countBefore(doc: *const Document, id: NodeId, of_type: bool) i32 {
    var n: i32 = 0;
    var s = prevElement(doc, id);
    while (s) |sid| : (s = prevElement(doc, sid)) if (!of_type or sameType(doc, sid, id)) {
        n += 1;
    };
    return n;
}

fn countAfter(doc: *const Document, id: NodeId, of_type: bool) i32 {
    var n: i32 = 0;
    var s = nextElement(doc, id);
    while (s) |sid| : (s = nextElement(doc, sid)) if (!of_type or sameType(doc, sid, id)) {
        n += 1;
    };
    return n;
}

fn nthMatches(nth: Nth, index: i32) bool {
    if (nth.a == 0) return index == nth.b;
    const diff = index - nth.b;
    if (@rem(diff, nth.a) != 0) return false;
    return @divTrunc(diff, nth.a) >= 0;
}

// ----------------------------------------------------------- specificity

/// A selector's specificity as one number: ids, then classes and
/// attributes and pseudo-classes, then types, ten bits each — so the
/// cascade compares by integer. `:is()`, `:not()` and `:has()` count as
/// their most specific argument; `:where()` counts nothing.
pub fn specificity(c: Complex) u32 {
    var ids: u32 = 0;
    var classes: u32 = 0;
    var types: u32 = 0;
    for (c.compounds) |comp| for (comp.simples) |s| switch (s) {
        .universal => {},
        .type => types += 1,
        .id => ids += 1,
        .class, .attr => classes += 1,
        .pseudo => |ps| switch (ps) {
            .not, .is, .has => |list| {
                var best: u32 = 0;
                for (list) |inner| best = @max(best, specificity(inner));
                ids += best >> 20;
                classes += (best >> 10) & 0x3ff;
                types += best & 0x3ff;
            },
            .where => {},
            // A pseudo-element counts as a type (Selectors 4 §17).
            .before, .after, .placeholder => types += 1,
            // CSS Scoping: a pseudo-class (element) plus its argument.
            .host, .host_context, .slotted => {
                if (ps == .slotted) types += 1 else classes += 1;
                const list: []const Complex = switch (ps) {
                    .host => |l| l orelse &.{},
                    .host_context => |l| l,
                    .slotted => |l| l,
                    else => unreachable,
                };
                var best: u32 = 0;
                for (list) |inner| best = @max(best, specificity(inner));
                ids += best >> 20;
                classes += (best >> 10) & 0x3ff;
                types += best & 0x3ff;
            },
            else => classes += 1,
        },
    };
    return (@as(u32, @min(ids, 1023)) << 20) | (@as(u32, @min(classes, 1023)) << 10) | @as(u32, @min(types, 1023));
}

// --------------------------------------------------------------- parsing

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    pos: usize = 0,

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.s.len) p.s[p.pos] else null;
    }

    fn skipWs(p: *Parser) void {
        while (p.peek()) |c| : (p.pos += 1) if (!isWs(c)) break;
    }

    fn isWs(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c;
    }

    fn isNameStart(c: u8) bool {
        return std.ascii.isAlphabetic(c) or c == '_' or c == '-' or c >= 0x80 or c == '\\';
    }

    fn isNameChar(c: u8) bool {
        return isNameStart(c) or std.ascii.isDigit(c);
    }

    /// An identifier with CSS escapes undone; one without escapes is a
    /// slice of the source.
    fn ident(p: *Parser) Error![]const u8 {
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) if (!isNameChar(c) or c == '\\') break;
        if (p.peek() != '\\') {
            if (p.pos == start) return error.Invalid;
            return p.s[start..p.pos];
        }
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.a, p.s[start..p.pos]);
        while (p.peek()) |c| {
            if (c == '\\') {
                p.pos += 1;
                // CSS Syntax §4.3.7: a backslash at the end of the input
                // is U+FFFD; one before a newline is no escape.
                const next = p.peek() orelse {
                    try out.appendSlice(p.a, "\u{fffd}");
                    break;
                };
                if (next == '\n' or next == '\r' or next == 0x0c) return error.Invalid;
                if (std.ascii.isHex(next)) {
                    // Six hex digits reach 0xFFFFFF: wider than a code point.
                    var cp: u32 = 0;
                    var digits: usize = 0;
                    while (p.peek()) |h| {
                        if (digits == 6 or !std.ascii.isHex(h)) break;
                        cp = cp * 16 + (std.fmt.charToDigit(h, 16) catch 0);
                        digits += 1;
                        p.pos += 1;
                    }
                    if (p.peek()) |ws| switch (ws) {
                        ' ', '\t', '\n', 0x0c => p.pos += 1,
                        '\r' => {
                            p.pos += 1;
                            if (p.peek() == '\n') p.pos += 1;
                        },
                        else => {},
                    };
                    // Zero, a surrogate or past the last code point: U+FFFD.
                    const ok = cp != 0 and cp <= 0x10ffff and !(cp >= 0xd800 and cp <= 0xdfff);
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(if (ok) @intCast(cp) else 0xfffd, &buf) catch unreachable;
                    try out.appendSlice(p.a, buf[0..n]);
                } else {
                    try out.append(p.a, next);
                    p.pos += 1;
                }
                continue;
            }
            if (!isNameChar(c)) break;
            try out.append(p.a, c);
            p.pos += 1;
        }
        if (p.pos == start) return error.Invalid;
        return out.items;
    }

    fn parseList(p: *Parser, relative: bool) Error![]const Complex {
        var list: std.ArrayList(Complex) = .empty;
        while (true) {
            p.skipWs();
            try list.append(p.a, try p.parseComplex(relative));
            p.skipWs();
            if (p.peek() == ',') {
                p.pos += 1;
                continue;
            }
            break;
        }
        return list.items;
    }

    fn parseComplex(p: *Parser, relative: bool) Error!Complex {
        var compounds: std.ArrayList(Compound) = .empty;
        var rel: ?Combinator = null;
        var comb: ?Combinator = null;
        if (relative) {
            p.skipWs();
            rel = p.parseCombinatorSymbol() orelse .descendant;
            p.skipWs();
        }
        while (true) {
            const simples = try p.parseCompound();
            if (simples.len == 0) return error.Invalid;
            try compounds.append(p.a, .{ .simples = simples, .combinator = comb });
            // A combinator, or the end.
            const had_ws = p.peek() != null and isWs(p.peek().?);
            p.skipWs();
            const c = p.peek() orelse break;
            if (c == ',' or c == ')') break;
            if (p.parseCombinatorSymbol()) |sym| {
                comb = sym;
                p.skipWs();
            } else if (had_ws) {
                comb = .descendant;
            } else return error.Invalid;
        }
        return .{ .compounds = compounds.items, .relative = rel };
    }

    fn parseCombinatorSymbol(p: *Parser) ?Combinator {
        const c = p.peek() orelse return null;
        const sym: Combinator = switch (c) {
            '>' => .child,
            '+' => .next_sibling,
            '~' => .subsequent_sibling,
            else => return null,
        };
        p.pos += 1;
        return sym;
    }

    fn parseCompound(p: *Parser) Error![]const Simple {
        var simples: std.ArrayList(Simple) = .empty;
        if (p.peek()) |c| {
            if (c == '*') {
                p.pos += 1;
                try simples.append(p.a, .universal);
            } else if (isNameStart(c) and c != '-' or (c == '-' and p.pos + 1 < p.s.len and isNameStart(p.s[p.pos + 1]))) {
                try simples.append(p.a, .{ .type = try p.ident() });
            }
        }
        while (p.peek()) |c| {
            switch (c) {
                '#' => {
                    p.pos += 1;
                    try simples.append(p.a, .{ .id = try p.ident() });
                },
                '.' => {
                    p.pos += 1;
                    try simples.append(p.a, .{ .class = try p.ident() });
                },
                '[' => {
                    p.pos += 1;
                    try simples.append(p.a, try p.parseAttr());
                },
                ':' => {
                    p.pos += 1;
                    if (p.peek() == ':') {
                        // A pseudo-element: its boxes are not built, so it
                        // matches nothing — but a list it is in stands.
                        p.pos += 1;
                        try simples.append(p.a, .{ .pseudo = try p.parsePseudoElement() });
                    } else try simples.append(p.a, .{ .pseudo = try p.parsePseudo() });
                },
                else => break,
            }
        }
        return simples.items;
    }

    fn parseAttr(p: *Parser) Error!Simple {
        p.skipWs();
        const name = try p.ident();
        p.skipWs();
        var op: AttrOp = .exists;
        var value: []const u8 = "";
        var insensitive = false;
        const c = p.peek() orelse return error.Invalid;
        if (c != ']') {
            op = switch (c) {
                '=' => .eq,
                '~' => .includes,
                '|' => .dash,
                '^' => .prefix,
                '$' => .suffix,
                '*' => .substring,
                else => return error.Invalid,
            };
            p.pos += 1;
            if (op != .eq) {
                if (p.peek() != '=') return error.Invalid;
                p.pos += 1;
            }
            p.skipWs();
            value = try p.stringOrIdent();
            p.skipWs();
            if (p.peek() == 'i' or p.peek() == 'I') {
                insensitive = true;
                p.pos += 1;
                p.skipWs();
            } else if (p.peek() == 's' or p.peek() == 'S') {
                p.pos += 1;
                p.skipWs();
            }
        }
        if (p.peek() != ']') return error.Invalid;
        p.pos += 1;
        return .{ .attr = .{ .name = name, .op = op, .value = value, .insensitive = insensitive } };
    }

    fn stringOrIdent(p: *Parser) Error![]const u8 {
        const c = p.peek() orelse return error.Invalid;
        if (c != '"' and c != '\'') return p.ident();
        p.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        while (p.peek()) |ch| {
            p.pos += 1;
            if (ch == c) return out.items;
            if (ch == '\\') {
                const n = p.peek() orelse return error.Invalid;
                p.pos += 1;
                if (n == '\n') continue;
                try out.append(p.a, n);
                continue;
            }
            try out.append(p.a, ch);
        }
        return error.Invalid;
    }

    const pseudo_elements = [_][]const u8{ "before", "after", "first-line", "first-letter", "marker", "placeholder", "selection", "backdrop", "file-selector-button", "cue", "slotted", "part", "highlight", "target-text", "spelling-error", "grammar-error", "details-content" };

    fn parsePseudoElement(p: *Parser) Error!Pseudo {
        const name = try p.ident();
        var known = std.ascii.startsWithIgnoreCase(name, "-webkit-");
        for (pseudo_elements) |pe| if (std.ascii.eqlIgnoreCase(pe, name)) {
            known = true;
        };
        if (!known) return error.Invalid;
        if (std.ascii.eqlIgnoreCase(name, "slotted")) {
            if (p.peek() != '(') return error.Invalid;
            p.pos += 1;
            p.skipWs();
            const list = try p.parseList(false);
            p.skipWs();
            if (p.peek() != ')') return error.Invalid;
            p.pos += 1;
            return .{ .slotted = list };
        }
        if (p.peek() == '(') try p.skipParens();
        if (std.ascii.eqlIgnoreCase(name, "before")) return .before;
        if (std.ascii.eqlIgnoreCase(name, "after")) return .after;
        if (std.ascii.eqlIgnoreCase(name, "placeholder") or std.ascii.eqlIgnoreCase(name, "-webkit-input-placeholder")) return .placeholder;
        return .never;
    }

    /// Past a balanced `( … )`.
    fn skipParens(p: *Parser) Error!void {
        var depth: usize = 0;
        while (p.peek()) |c| {
            p.pos += 1;
            if (c == '(') depth += 1;
            if (c == ')') {
                depth -= 1;
                if (depth == 0) return;
            }
        }
        return error.Invalid;
    }

    fn parsePseudo(p: *Parser) Error!Pseudo {
        const name = try p.ident();
        const eq = std.ascii.eqlIgnoreCase;
        // The legacy single-colon pseudo-elements.
        if (eq(name, "before")) return .before;
        if (eq(name, "after")) return .after;
        if (eq(name, "first-line") or eq(name, "first-letter")) return .never;
        if (p.peek() == '(' and (eq(name, "lang"))) {
            p.pos += 1;
            p.skipWs();
            const want = try p.stringOrIdent();
            p.skipWs();
            if (p.peek() != ')') return error.Invalid;
            p.pos += 1;
            return .{ .lang = want };
        }
        if (p.peek() == '(' and (eq(name, "host") or eq(name, "host-context"))) {
            p.pos += 1;
            p.skipWs();
            const list = try p.parseList(false);
            p.skipWs();
            if (p.peek() != ')') return error.Invalid;
            p.pos += 1;
            return if (eq(name, "host")) .{ .host = list } else .{ .host_context = list };
        }
        if (p.peek() == '(' and (eq(name, "dir") or eq(name, "state"))) {
            try p.skipParens();
            return .never;
        }
        if (p.peek() == '(') {
            p.pos += 1;
            p.skipWs();
            var out: Pseudo = undefined;
            if (eq(name, "not")) {
                out = .{ .not = try p.parseList(false) };
            } else if (eq(name, "is") or eq(name, "matches")) {
                out = .{ .is = try p.parseList(false) };
            } else if (eq(name, "where")) {
                out = .{ .where = try p.parseList(false) };
            } else if (eq(name, "has")) {
                out = .{ .has = try p.parseList(true) };
            } else if (eq(name, "nth-child")) {
                out = .{ .nth_child = try p.parseNth() };
            } else if (eq(name, "nth-last-child")) {
                out = .{ .nth_last_child = try p.parseNth() };
            } else if (eq(name, "nth-of-type")) {
                out = .{ .nth_of_type = try p.parseNth() };
            } else if (eq(name, "nth-last-of-type")) {
                out = .{ .nth_last_of_type = try p.parseNth() };
            } else return error.Invalid;
            p.skipWs();
            if (p.peek() != ')') return error.Invalid;
            p.pos += 1;
            return out;
        }
        if (eq(name, "root")) return .root;
        if (eq(name, "scope")) return .scope;
        if (eq(name, "empty")) return .empty;
        if (eq(name, "first-child")) return .first_child;
        if (eq(name, "last-child")) return .last_child;
        if (eq(name, "only-child")) return .only_child;
        if (eq(name, "first-of-type")) return .first_of_type;
        if (eq(name, "last-of-type")) return .last_of_type;
        if (eq(name, "only-of-type")) return .only_of_type;
        if (eq(name, "checked")) return .checked;
        if (eq(name, "disabled")) return .disabled;
        if (eq(name, "enabled")) return .enabled;
        if (eq(name, "link") or eq(name, "any-link")) return .link;
        if (eq(name, "required")) return .required;
        if (eq(name, "optional")) return .optional;
        if (eq(name, "read-write")) return .read_write;
        if (eq(name, "read-only")) return .read_only;
        if (eq(name, "placeholder-shown")) return .placeholder_shown;
        if (eq(name, "popover-open")) return .popover_open;
        if (eq(name, "hover")) return .hover;
        if (eq(name, "active")) return .active;
        if (eq(name, "focus") or eq(name, "focus-visible")) return .focus;
        if (eq(name, "focus-within")) return .focus_within;
        if (eq(name, "defined")) return .defined;
        if (eq(name, "host")) return .{ .host = null };
        // History and other states: valid, never matched here.
        const states = [_][]const u8{ "visited", "target", "target-within", "default", "indeterminate", "valid", "invalid", "in-range", "out-of-range", "user-invalid", "user-valid", "autofill", "fullscreen", "modal", "open", "closed", "playing", "paused", "blank", "current", "past", "future", "local-link" };
        for (states) |st| if (eq(name, st)) return .never;
        return error.Invalid;
    }

    /// `An+B`, `odd`, `even`, `3`, `-n+2`, `n`.
    fn parseNth(p: *Parser) Error!Nth {
        p.skipWs();
        const start = p.pos;
        while (p.peek()) |c| : (p.pos += 1) if (c == ')') break;
        const raw = std.mem.trim(u8, p.s[start..p.pos], " \t\n\r");
        var buf: [64]u8 = undefined;
        if (raw.len > buf.len) return error.Invalid;
        var n: usize = 0;
        for (raw) |c| if (c != ' ' and c != '\t') {
            buf[n] = std.ascii.toLower(c);
            n += 1;
        };
        const t = buf[0..n];
        if (std.mem.eql(u8, t, "odd")) return .{ .a = 2, .b = 1 };
        if (std.mem.eql(u8, t, "even")) return .{ .a = 2, .b = 0 };
        const ni = std.mem.indexOfScalar(u8, t, 'n') orelse {
            return .{ .a = 0, .b = std.fmt.parseInt(i32, t, 10) catch return error.Invalid };
        };
        const a_text = t[0..ni];
        const a: i32 = if (a_text.len == 0 or std.mem.eql(u8, a_text, "+")) 1 else if (std.mem.eql(u8, a_text, "-")) -1 else std.fmt.parseInt(i32, a_text, 10) catch return error.Invalid;
        const b_text = t[ni + 1 ..];
        const b: i32 = if (b_text.len == 0) 0 else std.fmt.parseInt(i32, if (b_text[0] == '+') b_text[1..] else b_text, 10) catch return error.Invalid;
        return .{ .a = a, .b = b };
    }
};

// ------------------------------------------------------------------ tests

const html = @import("html.zig");

fn count(a: std.mem.Allocator, doc: *const Document, sel_text: []const u8) !usize {
    const sel = try Selector.parse(a, sel_text);
    var out: std.ArrayList(NodeId) = .empty;
    try sel.queryAll(doc, dom.document_id, a, &out);
    return out.items.len;
}

test "selectors: hex escapes past the last code point, surrogates and a trailing backslash are U+FFFD" {
    // WPT dom/nodes/ParentNode-querySelector-escapes.html: `#\FFFFFF`
    // overflowed the code point it was summed into (a panic).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.parse(a, "<p id=\"&#xfffd;\"></p><p id=\"&#x10ffff;\"></p><p id=\"a&#xfffd;\"></p><p id=\"b c\"></p>", .{});
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#\\FFFFFF"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#\\110000"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#\\D800"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#\\0"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#\\10FFFF"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#a\\"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#b\\20\tc"));
}

test "selectors: simple, attribute, structural, combinators" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.parse(a,
        \\<!DOCTYPE html><title>t</title>
        \\<div id=main class="box big"><p class=x>one</p><p>two</p><a href="https://x.example/a.html" lang=en-US>l</a><span></span></div>
        \\<ul><li>1<li>2<li>3<li>4</ul><input type=checkbox checked disabled>
    , .{});
    try std.testing.expectEqual(@as(usize, 2), try count(a, doc, "p"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "#main"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "div.big.box"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "P.x"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[href^='https://']"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[href$=\".HTML\" i]"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[lang|=en]"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[class~=big]"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[class=box\\ big]"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "[class=\"box big\"]"));
    // Acid2's second line: an escaped space in an attribute value, under
    // an ancestor named by two attribute selectors.
    const doc2 = try html.parse(a, "<blockquote class=\"first one\"><address class=\"second two\"></address></blockquote>", .{});
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc2, "[class~=one].first.one"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc2, "[class~=one][class~=first] address"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc2, "[class=second\\ two]"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc2, "[class~=one][class~=first] [class=second\\ two][class=\"second two\"]"));
    try std.testing.expectEqual(@as(usize, 2), try count(a, doc, "div > p"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "p + p"));
    try std.testing.expectEqual(@as(usize, 3), try count(a, doc, "p.x ~ *"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "div p:first-child"));
    try std.testing.expectEqual(@as(usize, 2), try count(a, doc, "li:nth-child(2n+1)"));
    try std.testing.expectEqual(@as(usize, 2), try count(a, doc, "li:nth-child(even)"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "li:nth-last-child(1)"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "li:last-of-type"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "span:empty"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "div :not(p):not(a)"));
    try std.testing.expectEqual(@as(usize, 3), try count(a, doc, ":is(p, a)"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "div:has(> a)"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "ul:has(li)"));
    try std.testing.expectEqual(@as(usize, 0), try count(a, doc, "p:has(li)"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "input:checked:disabled"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, ":root"));
    try std.testing.expectEqual(@as(usize, 2), try count(a, doc, "title, span"));
    try std.testing.expectError(error.Invalid, Selector.parse(a, "p >"));
    // Interaction states and pseudo-elements parse (a list holding one
    // still applies its other selectors) and match nothing; an unknown
    // pseudo-class is invalid.
    try std.testing.expectEqual(@as(usize, 0), try count(a, doc, ":hover"));
    // Hover is the document's state: the chain from the hovered element up.
    var it = doc.walk(dom.document_id);
    while (it.next()) |id| if (doc.isHtml(id, "a")) {
        doc.hovered = id;
    };
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "a:hover"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "div:hover"));
    try std.testing.expectEqual(@as(usize, 0), try count(a, doc, "p:hover"));
    doc.hovered = null;
    try std.testing.expectEqual(@as(usize, 0), try count(a, doc, "p::before"));
    try std.testing.expectEqual(@as(usize, 1), try count(a, doc, "ul, a:focus, p::after"));
    try std.testing.expectError(error.Invalid, Selector.parse(a, ":bogus"));
    try std.testing.expectError(error.Invalid, Selector.parse(a, "p::bogus"));
    const sp = try Selector.parse(a, "#a .b.c p:first-child, :where(#x) span, :is(#y, .z)");
    try std.testing.expectEqual(@as(u32, (1 << 20) | (3 << 10) | 1), specificity(sp.list[0]));
    try std.testing.expectEqual(@as(u32, 1), specificity(sp.list[1]));
    try std.testing.expectEqual(@as(u32, 1 << 20), specificity(sp.list[2]));
}
