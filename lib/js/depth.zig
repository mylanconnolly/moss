//! How deep the engine's recursive passes may go: the parser, the scope
//! analysis and the compiler each recurse once per level of nesting the
//! source writes, at a native-stack cost per level that differs by
//! construct (aarch64 ReleaseSafe, 2026-12-17: a call's argument 2.1 KB,
//! a parenthesis, array or object 3.1 KB, a nested function 4.3 KB, an
//! arrow function 7 KB). A count of levels is wrong for all of them at
//! once, so the passes compare the stack itself with a floor: below it
//! they fail with a SyntaxError ("too much nesting") instead of running
//! off the stack. The embedder knows where its stack ends and sets the
//! floor (`heap.Heap.stack_lo`, the page domain's 1 MB stack less a
//! reserve); left at 0 the passes allow `default_budget` below the
//! first check. Chains (`a+b+c…`, `a?b:c?d:…`, `else if`, `a=b=c…`) are
//! iterated by every pass, so they cost nothing per link.
const std = @import("std");

/// Without a floor from the embedder: this much stack below the first
/// check (the host's threads have 8 MB).
pub const default_budget: usize = 1 << 20;

pub const Floor = struct {
    lo: usize = 0,

    /// True when the caller's frame is below the floor. The first call
    /// with no floor sets one `default_budget` below itself.
    pub inline fn deep(f: *Floor) bool {
        const sp = @frameAddress();
        if (f.lo == 0) f.lo = sp -| default_budget;
        return sp < f.lo;
    }
};
