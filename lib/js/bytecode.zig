//! The register machine's instruction set and the `Code` cell the
//! compiler produces and the VM runs. An instruction is one 64-bit
//! word — a 16-bit opcode and three 16-bit operands (`b`/`c` combine
//! into a 32-bit immediate for constants and jump targets) — so decode
//! is one load. Operands name registers in the frame: the callee's
//! parameters first, then locals, then the temporaries expressions use.
//!
//! Variables the compiler proves are never captured live in registers;
//! captured ones live in `Env` cells (one per scope instance, chained
//! to the enclosing scope), addressed by (hops, slot) resolved at
//! compile time. Only code under `with` or a direct `eval` looks
//! anything up by name at run time.
const std = @import("std");
const heap = @import("heap.zig");
const value = @import("value.zig");
const string = @import("string.zig");
const Cell = heap.Cell;
const Value = value.Value;
const String = string.String;

pub const Op = enum(u16) {
    nop,
    // ------------------------------------------------- moves and loads
    mov, // a = b
    ldc, // a = consts[bc]
    ldint, // a = int32(bc)
    ldundef, // a = undefined
    ldnull,
    ldtrue,
    ldfalse,
    ldempty, // a = the hole (TDZ)
    ldthis, // a = this (throws in a derived constructor before super())
    ldgthis, // a = the global object (an arrow's `this` at a script's top level)
    ldnewtarget,
    ldfunc, // a = the running function object
    ldhome, // a = the running function's home object (super)
    // ------------------------------------------------------ operators
    add, // a = b op c
    sub,
    mul,
    div,
    mod,
    exp,
    shl,
    shr,
    ushr,
    band,
    bor,
    bxor,
    lt,
    gt,
    le,
    ge,
    eq,
    ne,
    seq,
    sne,
    in,
    instanceof,
    neg, // a = op b
    pos, // a = ToNumber(b)
    tonumeric, // a = ToNumeric(b) (postfix update's old value)
    bnot,
    not,
    typeof,
    inc, // a = b + 1 (numeric b)
    dec,
    tostring, // a = ToString(b) (template literals)
    topropkey, // a = ToPropertyKey(b)
    toobject,
    // ---------------------------------------------------------- jumps
    jmp, // pc = bc
    jt, // if ToBoolean(a) pc = bc
    jf,
    jundef, // if a === undefined
    jnundef,
    jnullish, // if a == null
    jnnullish,
    isnullish, // a = (b == null)
    isnnullish, // a = (b != null)
    jempty, // if a is the hole
    jnempty,
    // ---------------------------------------------------- properties
    getprop, // a = b[props[c].key] (inline-cached)
    setprop, // a[props[b].key] = c
    getelem, // a = b[c]
    setelem, // a[b] = c
    delprop, // a = delete b[c]
    getsuper, // a = (b: home, b+1: this, b+2: key) super property
    setsuper, // (a: home, a+1: this, a+2: key) = c
    defown, // define own data property a[props[b].key] = c (literals)
    defelem, // define own a[b] = c
    defgetter, // a[b] = get c
    defsetter,
    defmethod, // a[b] = c (enumerable), c.home = a
    defmethodc, // class member: not enumerable
    defgetterc,
    defsetterc,
    sethome, // a.home = b
    bigint, // a = BigInt literal consts[bc]
    defproto, // a.__proto__ = b (literal)
    spreadobj, // CopyDataProperties(a, b), excluding the keys in array c (0xffff: none)
    getpriv, // a = b.#c (c a register holding the private key)
    setpriv, // a.#b = c
    haspriv, // a = #b in c
    defpriv, // define private field a.#b = c
    defprivmethod, // define private method a.#b = c (not writable)
    // ------------------------------------------------------- objects
    newobj, // a = {}
    newarr, // a = [] (capacity hint bc)
    arrpush, // a.push(b) (literal building; holes with ldempty)
    arrspread, // a.push(...b)
    regexp, // a = new RegExp(consts[b], consts[c])
    template, // a = the template object of templates[bc] (cached)
    closure, // a = a closure of functions[bc] over the current env
    class, // a = class with prototype parent b (or empty), constructor functions[c]
    setfields, // a.fields = b (the field initializer function)
    // --------------------------------------------------------- calls
    call, // a = b(b+1: this, b+2..: args) argc c
    callspread, // a = b(this b+1, args from array b+2)
    new, // a = new b(b+1..: args) argc c
    newspread, // a = new b(...array b+1)
    supercall, // a = super(b+2..: args) argc c; b: the constructor, b+1: new.target
    supercallspread,
    ret, // return a
    retundef,
    // --------------------------------------------------- environments
    pushenv, // env = new Env(scopes[bc]) child of env
    popenv,
    getenv, // a = env^b[c]
    setenv, // env^b[c] = a
    getenvchk, // like getenv, ReferenceError if the hole (TDZ)
    setenvchk, // like setenv, ReferenceError if the hole
    getglobal, // a = globals[bc] (ReferenceError if missing)
    setglobal, // globals[bc] = a
    setglobalstrict, // ReferenceError if missing (strict assignment)
    typeofglobal, // a = typeof globals[bc] (undefined if missing)
    getname, // a = lookup consts[bc] through with/eval scopes
    setname, // consts[bc] = a
    initname, // initialize the binding consts[bc] = a (no TDZ or const check)
    delname, // a = delete consts[bc]
    getnamethis, // a = the value of consts[bc], a+1 = its with-object base (or undefined)
    typeofname, // a = typeof consts[bc] (undefined when unresolvable)
    declvar, // declare var consts[bc] in the nearest variable environment (eval code)
    declfunc, // declare function consts[b] = c in the nearest variable environment (eval code)
    decllex, // declare a global lexical binding consts[bc] (script code; c: const when a != 0)
    initglobal, // initialize global binding globals[bc] = a (a declaration, no TDZ check)
    setthis, // this = a (a derived constructor after super())
    privname, // a = a fresh private name described by consts[bc]
    chktdz, // ReferenceError "consts[bc]" if a is the hole
    chkconst, // TypeError "consts[bc]" (assignment to a const)
    pushwith, // env = with-object env over a
    copyenv, // env = a copy of the current env (per-iteration bindings)
    initargs, // a = the arguments object
    initrest, // a = the rest array from parameter index bc
    // ----------------------------------------------------- exceptions
    throw, // throw a
    throwref, // throw ReferenceError(consts[bc])
    throwtype, // throw TypeError(consts[bc])
    pushtry, // handler at pc bc; the exception lands in a
    poptry,
    // ------------------------------------------------------ iteration
    iter, // a = GetIterator(b) (a: the iterator, a+1: its next)
    iterasync,
    iternext, // a = next value of iterator b, or the hole when done
    iterclose, // IteratorClose(a) (normal completion)
    iterclosethrow, // IteratorClose(a) in a throw completion (errors from close are swallowed)
    forin, // a = for-in enumerator of b
    forinnext, // a = next key of enumerator b, or the hole
    // ------------------------------------------------- generators
    yield, // suspend yielding b; on resumption a = the value sent, c = the kind (0 next, 1 throw, 2 return)
    yieldraw, // like yield, but b is yielded as the result object itself (yield*)
    await, // suspend on b; a = the settled value, c = the kind (0 fulfilled, 1 rejected)
    genstart, // the generator prologue: suspend after arguments are bound
    modinit, // a module's environment exists: suspend until evaluation
    getimport, // a = the import binding env^b[c] (an ImportCell), live
    ystep, // yield* step: b: iterator, b+1: next, b+2: kind, b+3: received → a = inner result (hole: return received), a+1 unused
    iterstep, // a = Call(next b+1, iterator b) — the raw result
    iterresult, // a = value of result object b, or the hole when done (TypeError if not an object)
    iterdone, // a = ToBoolean(b.done)
    itervalue, // a = b.value
    iterreturn, // a = Call(return, iterator b) or undefined without one; marks b+1 closed
    chkobj, // TypeError unless a is an object
    // ------------------------------------------------------- misc
    eval, // a = direct eval of b (argc c at b+..)
    importmeta,
    importcall,
    debugger,

    pub fn name(op: Op) []const u8 {
        return @tagName(op);
    }
};

pub const Insn = packed struct(u64) {
    op: Op,
    a: u16 = 0,
    b: u16 = 0,
    c: u16 = 0,

    pub fn bc(i: Insn) u32 {
        return @as(u32, i.b) | (@as(u32, i.c) << 16);
    }
    pub fn withBc(op: Op, a: u16, v: u32) Insn {
        return .{ .op = op, .a = a, .b = @truncate(v), .c = @truncate(v >> 16) };
    }
};

/// A property site's inline cache: the shape seen and the slot. Kept
/// small — a real site's bundle has ten thousand sites per 300 KB of
/// source, and these outweighed its instructions (2026-09-28) — so the
/// second entry, which few sites need, lives out of line.
pub const InlineCache = struct {
    shape: ?*anyopaque = null,
    /// The property was found on the prototype at `holder` (the shape
    /// is the receiver's; the holder's shape must match too, and `epoch`
    /// the low bits of `Objects.proto_epoch`: a prototype between the
    /// receiver and the holder may have gained the key since).
    holder: ?*anyopaque = null,
    holder_shape: ?*anyopaque = null,
    /// A store site that added the property: the receiver's shape
    /// afterwards, valid while no prototype anywhere has changed since
    /// (`Objects.proto_epoch`, its low bits).
    add_shape: ?*anyopaque = null,
    /// More read entries, for a site that sees more than one shape.
    more: ?*IcMore = null,
    slot: u32 = 0,
    epoch: u32 = 0,
};

/// A read site's entries past its first, made when it sees a second
/// shape: three more (polymorphic up to four), replaced in turn after
/// that; a site past four shapes leans on the VM's megamorphic cache.
pub const IcMore = struct {
    e: [3]IcEntry = @splat(.{}),
    next: u8 = 0,
};
pub const IcEntry = struct {
    shape: ?*anyopaque = null,
    holder: ?*anyopaque = null,
    holder_shape: ?*anyopaque = null,
    slot: u32 = 0,
    epoch: u32 = 0,
};

/// The receiver "shape" a read site caches for a string primitive: no
/// object has it, so only a string meets it (the lookup started at
/// String.prototype, which the entry names as its holder).
pub var string_receiver: u8 = 0;

pub const PropSite = struct { key: *String, ic: InlineCache = .{} };
pub const GlobalSite = struct { name: *String, ic: InlineCache = .{} };

/// A scope's layout: what each Env slot holds. `names` is what `eval`
/// and `with` resolve against; `consts` marks immutable bindings.
pub const ScopeInfo = struct {
    names: []*String,
    consts: []bool,
    /// A variable environment: a function's, a parameter-expression
    /// scope's, a module's (`var` declarations in an eval land here; an
    /// eval's own scope is not one — EvalDeclarationInstantiation puts
    /// sloppy eval's vars in the caller's).
    is_function: bool = false,
    /// The parameter-expression scope of a function (its parameters and
    /// `arguments` are bound here; a var an eval in a default declares
    /// over one of them is the SyntaxError of §19.2.1.3 step 3.d).
    is_params: bool = false,
    /// A `with` object environment (the slot holds the object).
    is_with: bool = false,
    /// Lexical (TDZ) slots start as the hole; others as undefined.
    lexical: []bool,
    /// Import bindings: the slot holds the indirection cell, read
    /// through it (a stub compiled against a module's chain must know).
    imports: []bool = &.{},
    /// A function scope with a direct eval: `var`s may be added later
    /// (`Env.extra`), so nothing under it resolves to a fixed slot.
    dynamic: bool = false,
};

/// A template literal site: the strings, and the object made on first use.
pub const TemplateSite = struct {
    cooked: []?*String,
    raw: []*String,
    cached: Value = Value.undefined_,
};

/// A scope instance at run time.
pub const Env = extern struct {
    header: Cell,
    parent: ?*Env,
    info: *const ScopeInfo,
    /// Bindings a direct eval added by name (a dictionary object), or
    /// the object of a `with` scope.
    extra: ?*Cell,
    /// The code whose tables `info` lives in: kept alive with the
    /// environment (a closure made in eval code outlives the eval).
    owner: ?*Code,
    count: u32,
    _pad: u32 = 0,

    pub fn cell(e: *Env) *Cell {
        return &e.header;
    }
    pub fn slotsPtr(e: *Env) [*]Value {
        const base: [*]u8 = @ptrCast(e);
        return @ptrCast(@alignCast(base + @sizeOf(Env)));
    }
    pub fn slots(e: *Env) []Value {
        return e.slotsPtr()[0..e.count];
    }
    pub fn up(e: *Env, hops: u32) *Env {
        var cur = e;
        var n = hops;
        while (n > 0) : (n -= 1) cur = cur.parent.?;
        return cur;
    }
    pub fn trace(e: *Env, m: *heap.Marker) void {
        if (e.parent) |p| m.markCell(p.cell());
        m.markCell(e.extra);
        if (e.owner) |o| m.markCell(o.cell());
        for (e.slots()) |v| m.markValue(v);
    }
};

pub const FunctionKind = enum(u8) { normal, arrow, method, getter, setter, class_constructor, derived_constructor, field_init, static_block, generator, async_function, async_generator, async_arrow };

/// The source text a script's codes share, freed with the last of them.
/// A big script's text is kept packed — LZ4 in 16 KB blocks, about four
/// to one on minified code — and unpacked by the span a lazy compile
/// or a `toString` wants; a small one stays plain. GitHub's page held
/// 6 MB of module text in the bookkeeping heap (2026-09-28).
pub const Source = struct {
    /// The whole text when plain; empty when packed.
    text: []u8,
    refs: usize,
    name: []u8,
    /// The text's length either way.
    len: usize = 0,
    blocks: ?Packed = null,
    pub const block_bits = 14;
    pub const block: usize = 1 << block_bits;
    /// Texts under this stay plain.
    pub const pack_from: usize = block;
    pub const Packed = struct {
        /// The blocks' bytes back to back; `offsets[i]..offsets[i+1]` is block i.
        data: []u8,
        offsets: []u32,
        /// One bit per block: stored raw (LZ4 would not have made it smaller).
        raw: []u8,
        /// Per block: the line feeds before it, and where the line that
        /// holds its first byte starts. `lineCol` unpacks one block, not
        /// every block before the position (an Error's `stack` on a
        /// 1.6 MB bundle unpacked it whole per frame: 2.5 ms a getter).
        lines: []u32,
        line_start: []u32,
    };

    /// The heap's unpacked blocks: what a lazy compile parses. A packed
    /// source's function is parsed from the block that holds it, in
    /// place — no copy, every position absolute — when it lies in one
    /// (most do: 95% of a heavy load's), from a copy of its blocks when
    /// it spans more. The blocks of every packed source the heap's code
    /// uses share `slots` slots, least recently used first out; a slot
    /// holds a reference to its source. Before (2026-12-18) each lazy
    /// compile unpacked one to three blocks into its scratch, copied from
    /// a four-block cache per source when it could (64 KB a source),
    /// 5 us a function whatever its size.
    ///
    /// The options measured on the heavy load (host): a cache of 8, 16,
    /// 32 or 64 blocks hit 75, 80, 87 and 93% of 2,825 block reads; the
    /// whole text of every source kept unpacked while compiles used it
    /// took the unpacking from 28.5 ms to 6 ms and cost 3.1 MB of
    /// bookkeeping at the peak; 32 blocks, 512 KB, took it to 11 ms for
    /// less than the per-source caches held.
    ///
    /// A slot's bytes are taken when a block first needs it (a page with
    /// one small packed script uses a few), and the whole cache goes back
    /// at the first collection after which no compile used it, so a page
    /// done loading holds none of it.
    pub const BlockCache = struct {
        slots: [slot_count]Slot = @splat(.{}),
        tick: u32 = 0,
        /// A view since the last collection (`dropCache`).
        viewed: bool = true,
        pub const Slot = struct { src: ?*Source = null, index: u32 = 0, used: u32 = 0, bytes: ?*[block]u8 = null };
        pub const slot_count = 32;
    };

    /// Reads that found their block, that unpacked it, and views that
    /// spanned blocks, over every heap (a tool's report).
    pub var block_stats: struct { hits: usize = 0, misses: usize = 0, spans: usize = 0 } = .{};

    /// A view of `[lo, hi)` for a parser: the returned text is a slice
    /// whose bytes are valid from the block holding `lo` to its end, so
    /// every position stays absolute and the lexer meets the end of the
    /// text where the function ends (`viewFunction`), or a margin after
    /// it (`view`). `buf` is what was unpacked (empty when nothing was
    /// or for a plain source); it belongs to `a`.
    pub const View = struct { text: []const u8, buf: []u8 };

    pub fn init(a: std.mem.Allocator, text: []const u8, name: []const u8) std.mem.Allocator.Error!*Source {
        const s = try a.create(Source);
        errdefer a.destroy(s);
        s.* = .{ .text = &.{}, .refs = 0, .name = try a.dupe(u8, name), .len = text.len };
        errdefer a.free(s.name);
        if (text.len < pack_from) {
            s.text = try a.dupe(u8, text);
            return s;
        }
        const lz4 = @import("../lz4.zig");
        const n = (text.len + block - 1) / block;
        var data = try a.alloc(u8, text.len + n * 16);
        errdefer a.free(data);
        const offsets = try a.alloc(u32, n + 1);
        errdefer a.free(offsets);
        const raw = try a.alloc(u8, (n + 7) / 8);
        errdefer a.free(raw);
        @memset(raw, 0);
        var tbl: lz4.EncTable = undefined;
        var op: usize = 0;
        for (0..n) |i| {
            offsets[i] = @intCast(op);
            const plain = text[i * block .. @min(text.len, (i + 1) * block)];
            // A block that does not shrink is kept as it is.
            const room = data[op..];
            const packed_len = lz4.compress(plain, room[0..@min(room.len, plain.len - 1)], &tbl);
            if (packed_len) |pl| {
                op += pl;
            } else {
                @memcpy(data[op .. op + plain.len], plain);
                raw[i / 8] |= @as(u8, 1) << @intCast(i % 8);
                op += plain.len;
            }
        }
        offsets[n] = @intCast(op);
        const lines = try a.alloc(u32, n);
        errdefer a.free(lines);
        const line_start = try a.alloc(u32, n);
        errdefer a.free(line_start);
        {
            var nl: u32 = 0;
            var ls: u32 = 0;
            for (0..n) |i| {
                lines[i] = nl;
                line_start[i] = ls;
                const plain = text[i * block .. @min(text.len, (i + 1) * block)];
                for (plain, 0..) |ch, k| if (ch == '\n') {
                    nl += 1;
                    ls = @intCast(i * block + k + 1);
                };
            }
        }
        if (a.resize(data, op)) data = data[0..op] else {
            const tight = try a.dupe(u8, data[0..op]);
            a.free(data);
            data = tight;
        }
        s.blocks = .{ .data = data, .offsets = offsets, .raw = raw, .lines = lines, .line_start = line_start };
        return s;
    }

    pub fn deinit(s: *Source, a: std.mem.Allocator) void {
        if (s.blocks) |p| {
            a.free(p.data);
            a.free(p.offsets);
            a.free(p.raw);
            a.free(p.lines);
            a.free(p.line_start);
        }
        a.free(s.text);
        a.free(s.name);
        a.destroy(s);
    }

    fn blockCount(s: *const Source) usize {
        return (s.len + block - 1) / block;
    }

    /// Block `i` into `dst` (at least `block` bytes); the bytes written.
    fn unpackBlock(s: *const Source, i: usize, dst: []u8) usize {
        const p = s.blocks.?;
        const bytes = p.data[p.offsets[i]..p.offsets[i + 1]];
        const want = @min(block, s.len - i * block);
        if (p.raw[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0) {
            @memcpy(dst[0..want], bytes[0..want]);
            return want;
        }
        const lz4 = @import("../lz4.zig");
        return lz4.decompress(bytes, dst[0..want]) catch 0;
    }

    pub fn view(s: *const Source, lo: usize, hi: usize, a: std.mem.Allocator) std.mem.Allocator.Error!View {
        if (s.blocks == null) return .{ .text = s.text, .buf = &.{} };
        const b0 = @min(lo, s.len -| 1) >> block_bits;
        const last = @min(s.len, hi + 1024);
        const b1 = @min(s.blockCount() - 1, (last -| 1) >> block_bits);
        const buf = try a.alloc(u8, (b1 - b0 + 1) * block);
        var i = b0;
        while (i <= b1) : (i += 1) _ = s.unpackBlock(i, buf[(i - b0) * block ..]);
        const base: [*]const u8 = @ptrFromInt(@intFromPtr(buf.ptr) - b0 * block);
        return .{ .text = base[0..s.len], .buf = buf };
    }

    /// `view` for a lazy compile: `[lo, hi)`, the function's span, and the
    /// text ends at `hi` — the parse of a function stops at its end, and
    /// past it the lexer sees the end of the text, never bytes outside
    /// what was unpacked (`view`'s margin guarded only the token after
    /// the closing brace). In place in the heap's block cache when the
    /// span lies in one block, else copied into `a` from the cache.
    pub fn viewFunction(s: *Source, lo: usize, hi: usize, a: std.mem.Allocator, h: *heap.Heap) std.mem.Allocator.Error!View {
        if (s.blocks == null) return .{ .text = s.text[0..@min(hi, s.len)], .buf = &.{} };
        const end = @min(hi, s.len);
        const c = cacheOf(h) orelse return s.viewPlain(lo, end, a);
        c.viewed = true;
        const b0 = @min(lo, s.len -| 1) >> block_bits;
        const b1 = @max(b0, (end -| 1) >> block_bits);
        if (b0 == b1) {
            const bytes = cachedBlock(c, s, b0, h) orelse return s.viewPlain(lo, end, a);
            const base: [*]const u8 = @ptrFromInt(@intFromPtr(bytes) - b0 * block);
            return .{ .text = base[0..end], .buf = &.{} };
        }
        block_stats.spans += 1;
        const n = (b1 - b0 + 1) * block;
        // `rawAlloc`: no 0xAA fill in a safe build; every byte the text
        // shows is written below.
        const buf = (a.rawAlloc(n, .@"1", @returnAddress()) orelse return error.OutOfMemory)[0..n];
        var i = b0;
        while (i <= b1) : (i += 1) {
            const dst = buf[(i - b0) * block ..];
            if (cachedBlock(c, s, i, h)) |bytes| {
                const want = @min(block, s.len - i * block);
                @memcpy(dst[0..want], bytes[0..want]);
            } else _ = s.unpackBlock(i, dst);
        }
        const base: [*]const u8 = @ptrFromInt(@intFromPtr(buf.ptr) - b0 * block);
        return .{ .text = base[0..end], .buf = buf };
    }

    /// `view`, ending at `end` (no room for the cache).
    fn viewPlain(s: *Source, lo: usize, end: usize, a: std.mem.Allocator) std.mem.Allocator.Error!View {
        const v = try s.view(lo, end, a);
        return .{ .text = v.text[0..end], .buf = v.buf };
    }

    /// The heap's block cache, made on its first use (in `h.meta`).
    fn cacheOf(h: *heap.Heap) ?*BlockCache {
        if (h.block_cache) |p| return @ptrCast(@alignCast(p));
        const c = h.meta.create(BlockCache) catch return null;
        c.* = .{};
        h.block_cache = c;
        h.drop_block_cache = dropCache;
        return c;
    }

    /// After a collection: a cache no compile used since the last goes,
    /// every slot's reference given back (`all`: the heap's teardown).
    fn dropCache(h: *heap.Heap, all: bool) void {
        const c: *BlockCache = @ptrCast(@alignCast(h.block_cache orelse return));
        if (c.viewed and !all) {
            c.viewed = false;
            return;
        }
        for (&c.slots) |*sl| {
            if (sl.src) |src| src.release(h.meta);
            if (sl.bytes) |b| h.meta.destroy(b);
        }
        h.meta.destroy(c);
        h.block_cache = null;
    }

    /// One reference less; the last frees it.
    fn release(s: *Source, a: std.mem.Allocator) void {
        s.refs -= 1;
        if (s.refs == 0) s.deinit(a);
    }

    /// Block `i` of `s`, from the cache or unpacked into a slot: one not
    /// yet given bytes while there is room for them, else the least
    /// recently used. Null when no slot can hold it (no room at all).
    fn cachedBlock(c: *BlockCache, s: *Source, i: usize, h: *heap.Heap) ?*[block]u8 {
        c.tick +%= 1;
        var victim: ?*BlockCache.Slot = null;
        var empty: ?*BlockCache.Slot = null;
        for (&c.slots) |*sl| {
            if (sl.src == s and sl.index == i) {
                sl.used = c.tick;
                block_stats.hits += 1;
                return sl.bytes.?;
            }
            if (sl.bytes == null) {
                if (empty == null) empty = sl;
            } else if (victim == null or sl.used < victim.?.used) victim = sl;
        }
        block_stats.misses += 1;
        const slot = blk: {
            if (empty) |e| {
                if (h.meta.create([block]u8)) |b| {
                    e.bytes = b;
                    break :blk e;
                } else |_| {}
            }
            break :blk victim orelse return null;
        };
        // The slot's reference moves to this source (taken first: the
        // old one may be this source too).
        s.refs += 1;
        if (slot.src) |old| old.release(h.meta);
        slot.src = s;
        slot.index = @intCast(i);
        slot.used = c.tick;
        _ = s.unpackBlock(i, slot.bytes.?);
        return slot.bytes.?;
    }

    /// `[lo, hi)` copied into `out` (as much as fits); the bytes written.
    pub fn read(s: *const Source, lo: usize, hi_in: usize, out: []u8) []u8 {
        const hi = @min(hi_in, s.len);
        if (lo >= hi) return out[0..0];
        const n = @min(hi - lo, out.len);
        if (s.blocks == null) {
            @memcpy(out[0..n], s.text[lo .. lo + n]);
            return out[0..n];
        }
        var tmp: [block]u8 = undefined;
        var done: usize = 0;
        while (done < n) {
            const at = lo + done;
            const bi = at >> block_bits;
            const got = s.unpackBlock(bi, &tmp);
            const off = at - bi * block;
            if (off >= got) break;
            const take = @min(n - done, got - off);
            @memcpy(out[done .. done + take], tmp[off .. off + take]);
            done += take;
        }
        return out[0..done];
    }

    /// `[lo, hi)` as a copy of its own, in `a`.
    pub fn slice(s: *const Source, lo: usize, hi: usize, a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const out = try a.alloc(u8, @min(hi, s.len) -| lo);
        return s.read(lo, hi, out);
    }

    /// The line and column (both from 1) of `pos`.
    pub fn lineCol(s: *const Source, pos_in: usize) [2]usize {
        const pos = @min(pos_in, s.len);
        var line: usize = 1;
        var col: usize = 1;
        if (s.blocks == null) {
            for (s.text[0..pos]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            return .{ line, col };
        }
        // The block that holds it, from the index: the line feeds before
        // the block, then the block itself up to the position.
        const p = s.blocks.?;
        if (p.lines.len == 0) return .{ line, col };
        const bi = @min(pos >> block_bits, p.lines.len - 1);
        var tmp: [block]u8 = undefined;
        const got = s.unpackBlock(bi, &tmp);
        line = 1 + p.lines[bi];
        var ls: usize = p.line_start[bi];
        const upto = @min(got, pos - bi * block);
        for (tmp[0..upto], 0..) |ch, k| if (ch == '\n') {
            line += 1;
            ls = bi * block + k + 1;
        };
        col = pos - ls + 1;
        return .{ line, col };
    }
};

pub const Position = struct { pc: u32, pos: u32 };

/// A compiled function's body and tables (in the embedder's memory,
/// owned by the `Code` cell).
pub const CodeData = struct {
    insns: []Insn = &.{},
    consts: []Value = &.{},
    functions: []*Code = &.{},
    props: []PropSite = &.{},
    globals: []GlobalSite = &.{},
    scopes: []*ScopeInfo = &.{},
    templates: []TemplateSite = &.{},
    positions: []Position = &.{},
    nregs: u32 = 0,
    nparams: u32 = 0,
    /// The number of formal parameters for `length` (before a default
    /// or the rest).
    length: u32 = 0,
    kind: FunctionKind = .normal,
    strict: bool = false,
    /// Parameters get their own environment (non-simple parameters with
    /// closures in defaults).
    uses_this: bool = false,
    uses_arguments: bool = false,
    has_direct_eval: bool = false,
    is_constructor: bool = false,
    /// The name, for `name` and stack traces (null for anonymous).
    name: ?*String = null,
    source: ?*Source = null,
    start: u32 = 0,
    end: u32 = 0,
    /// The function-scope info, when the function's scope is an Env.
    function_scope: ?*ScopeInfo = null,
    /// The module record this code was compiled for (import.meta,
    /// import() resolution), or null for a script.
    module: ?*anyopaque = null,
    /// A stub: the function's source, name, length and kind are known,
    /// its body is compiled on the first call (`compiler.compileLazy`).
    lazy: bool = false,
    /// How a stub is parsed again: 0 an expression (a function or an
    /// arrow at `start`), 1 a declaration (its name is the enclosing
    /// scope's binding), 2 a method, getter or setter at `lazy_params`.
    lazy_form: u8 = 0,
    lazy_params: u32 = 0,
    /// A mapped arguments object's aliasing: the environment slot of
    /// each parameter index (`unmapped` for a duplicate name's earlier
    /// index); empty when the arguments object is unmapped.
    param_slots: []u32 = &.{},
    /// Sloppy eval code: the names its `var` and function declarations
    /// put in the caller's variable environment, checked against the
    /// environments between (EvalDeclarationInstantiation) before the
    /// code runs.
    eval_vars: []*String = &.{},
    eval_funcs: []*String = &.{},

    pub const unmapped: u32 = 0xFFFF_FFFF;

    pub fn deinit(d: *CodeData, a: std.mem.Allocator) void {
        a.free(d.insns);
        a.free(d.consts);
        a.free(d.functions);
        // A site that saw a second shape holds an entry of its own
        // (`getPropSlow`): it went with nothing (2026-12-17).
        for (d.props) |p| if (p.ic.more) |m| a.destroy(m);
        a.free(d.props);
        a.free(d.globals);
        for (d.scopes) |s| {
            a.free(s.names);
            a.free(s.consts);
            a.free(s.lexical);
            a.free(s.imports);
            a.destroy(s);
        }
        a.free(d.scopes);
        a.free(d.eval_vars);
        a.free(d.eval_funcs);
        for (d.templates) |t| {
            a.free(t.cooked);
            a.free(t.raw);
        }
        a.free(d.templates);
        a.free(d.positions);
        a.free(d.param_slots);
        if (d.source) |src| {
            src.refs -= 1;
            if (src.refs == 0) src.deinit(a);
        }
    }

    /// The source position of `pc`, for error messages.
    pub fn posOf(d: *const CodeData, pc: u32) u32 {
        var best: u32 = 0;
        for (d.positions) |p| {
            if (p.pc > pc) break;
            best = p.pos;
        }
        return best;
    }
};

pub const Code = extern struct {
    header: Cell,
    data: *CodeData,

    pub fn cell(c: *Code) *Cell {
        return &c.header;
    }
    pub fn trace(c: *Code, m: *heap.Marker) void {
        const d = c.data;
        for (d.consts) |v| m.markValue(v);
        for (d.functions) |f| m.markCell(f.cell());
        for (d.props) |p| m.markCell(p.key.cell());
        for (d.globals) |g| m.markCell(g.name.cell());
        for (d.scopes) |s| for (s.names) |n| m.markCell(n.cell());
        for (d.templates) |t| {
            for (t.cooked) |cs| if (cs) |x| m.markCell(x.cell());
            for (t.raw) |r| m.markCell(r.cell());
            m.markValue(t.cached);
        }
        if (d.name) |n| m.markCell(n.cell());
    }
};

/// Print a code's instructions (debugging; `JS_DUMP=1` in the runner).
pub fn dump(w: anytype, c: *const Code, strings: *string.Strings, a: std.mem.Allocator) !void {
    const d = c.data;
    try w.print("code nregs={d} nparams={d} kind={s} strict={}\n", .{ d.nregs, d.nparams, @tagName(d.kind), d.strict });
    for (d.insns, 0..) |i, pc| {
        try w.print("  {d:4} {s} {d} {d} {d}", .{ pc, i.op.name(), i.a, i.b, i.c });
        switch (i.op) {
            .ldc => {
                const v = d.consts[i.bc()];
                if (v.isString()) {
                    const s = try strings.toUtf8(a, v.asCell().as(String));
                    defer a.free(s);
                    try w.print("  ; \"{s}\"", .{s});
                } else if (v.isNumber()) try w.print("  ; {d}", .{v.asNumber()});
            },
            .getprop, .defown => {
                const s = try strings.toUtf8(a, d.props[i.c].key);
                defer a.free(s);
                try w.print("  ; .{s}", .{s});
            },
            .setprop => {
                const s = try strings.toUtf8(a, d.props[i.b].key);
                defer a.free(s);
                try w.print("  ; .{s}", .{s});
            },
            .getglobal, .setglobal, .setglobalstrict, .typeofglobal => {
                const s = try strings.toUtf8(a, d.globals[i.bc()].name);
                defer a.free(s);
                try w.print("  ; {s}", .{s});
            },
            else => {},
        }
        try w.writeAll("\n");
    }
    for (d.functions, 0..) |f, n| {
        try w.print("function {d}:\n", .{n});
        try dump(w, f, strings, a);
    }
}

test "bytecode: an instruction is one word and the immediate round-trips" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Insn));
    const i = Insn.withBc(.jmp, 0, 0x12345678);
    try std.testing.expectEqual(@as(u32, 0x12345678), i.bc());
}

test "source: a big text packs in blocks and reads back by span, view and line" {
    const a = std.testing.allocator;
    // Repetitive text, 100 KB: it packs; every 1000th byte a newline.
    const n: usize = 100_000;
    const text = try a.alloc(u8, n);
    defer a.free(text);
    for (text, 0..) |*c, i| c.* = if (i % 1000 == 999) '\n' else "function f(){ return a + b; }"[i % 29];
    const s = try Source.init(a, text, "big.js");
    defer s.deinit(a);
    try std.testing.expect(s.blocks != null);
    try std.testing.expect(s.blocks.?.data.len < n / 2);
    try std.testing.expectEqual(n, s.len);
    // A span across a block boundary, three ways.
    const lo: usize = Source.block - 100;
    const hi: usize = Source.block + 300;
    const copy = try s.slice(lo, hi, a);
    defer a.free(copy);
    try std.testing.expectEqualStrings(text[lo..hi], copy);
    var small: [64]u8 = undefined;
    try std.testing.expectEqualStrings(text[lo .. lo + 64], s.read(lo, hi, &small));
    const v = try s.view(lo, hi, a);
    defer a.free(v.buf);
    try std.testing.expectEqual(n, v.text.len);
    try std.testing.expectEqualStrings(text[lo..hi], v.text[lo..hi]);
    try std.testing.expectEqualStrings(text[hi .. hi + 1024], v.text[hi .. hi + 1024]); // the margin after
    // Lines: one every 1000 bytes.
    const lc = s.lineCol(45_500);
    try std.testing.expectEqual(@as(usize, 46), lc[0]);
    try std.testing.expectEqual(@as(usize, 501), lc[1]);
    // The index answers as a walk of the text from its start would, at
    // block edges and the very end too.
    for ([_]usize{ 0, 1, 998, 999, 1000, Source.block - 1, Source.block, Source.block + 1, 3 * Source.block + 7, n - 1, n }) |pos| {
        var line: usize = 1;
        var col: usize = 1;
        for (text[0..pos]) |ch| if (ch == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        };
        const got = s.lineCol(pos);
        try std.testing.expectEqual(line, got[0]);
        try std.testing.expectEqual(col, got[1]);
    }
    // A function's view through the heap's block cache: the same bytes,
    // in place when the span lies in one block, ending where it does;
    // the cache's slots hold references, given back at the heap's
    // teardown. (The test holds a reference of its own, as a code would.)
    s.refs += 1;
    {
        var region: [64 << 10]u8 align(16) = undefined;
        var hp = heap.Heap.init(&region, a, struct {
            fn t(_: *heap.Heap, _: *heap.Cell, _: *heap.Marker) void {}
        }.t);
        defer hp.deinit();
        for ([_]usize{ lo, lo + 5, 5 * Source.block + 3, 2 * Source.block, 4 * Source.block, lo }) |at| {
            const fv = try s.viewFunction(at, at + 400, a, &hp);
            defer if (fv.buf.len > 0) a.rawFree(fv.buf, .@"1", @returnAddress());
            try std.testing.expectEqual(at + 400, fv.text.len);
            try std.testing.expectEqualStrings(text[at .. at + 400], fv.text[at .. at + 400]);
            // In place when one block holds it.
            try std.testing.expectEqual((at >> Source.block_bits) != ((at + 399) >> Source.block_bits), fv.buf.len > 0);
        }
        try std.testing.expect(Source.block_stats.hits >= 2 and Source.block_stats.misses >= 4);
        try std.testing.expect(s.refs > 1);
        hp.collect(); // viewed since: kept
        try std.testing.expect(hp.block_cache != null);
        hp.collect(); // not since the last: gone, its references given back
        try std.testing.expect(hp.block_cache == null);
        try std.testing.expectEqual(@as(usize, 1), s.refs);
        _ = try s.viewFunction(lo + 5, lo + 50, a, &hp); // again; the teardown frees it
    }
    try std.testing.expectEqual(@as(usize, 1), s.refs);
    s.refs -= 1;
    // A small text stays plain and answers the same.
    const small_src = try Source.init(a, "let x = 1;\nlet y = 2;", "s.js");
    defer small_src.deinit(a);
    try std.testing.expect(small_src.blocks == null);
    try std.testing.expectEqual(@as(usize, 2), small_src.lineCol(15)[0]);
}
