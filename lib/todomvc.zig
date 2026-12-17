//! The TodoMVC corpus's test binary (`zig build test` runs it beside the
//! library's own, filtered to "todomvc", so the apps run in parallel
//! with the rest): see `web/todomvc_test.zig`.
test {
    _ = @import("web/todomvc_test.zig");
}
