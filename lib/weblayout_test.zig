//! The fast loop for layout work: `zig test lib/weblayout_test.zig`
//! runs the layout's tests and the invalidation and incremental layout
//! sweeps (`web/invalidate.zig`) without the rest of the library's
//! (`--test-filter incremental` for the sweep alone; `INC_ONLY=name` for
//! one reftest page).
test {
    _ = @import("web/layout.zig");
    _ = @import("web/invalidate.zig");
}
