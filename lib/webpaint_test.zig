//! The fast loop for paint work: `zig test lib/webpaint_test.zig` runs
//! the painter's tests (the reftests among them; `--test-filter
//! reftests` for those alone) and the filters' without the rest of the
//! library's.
test {
    _ = @import("web/paint.zig");
    _ = @import("web/filter.zig");
}
