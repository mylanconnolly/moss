//! Reusable native document/session tabs, bound to this frame: the strip
//! itself is the toolkit's (lib/ui/paint.zig), painted with `wf.brush()`.
//! This widget does not own documents.
const wf = @import("windowframe.zig");
const ui = @import("mosslib").ui;
pub const State = ui.tabs.State;
pub const Hit = ui.tabs.Hit;
pub const Item = ui.paint.TabItem;
pub fn height() usize {
    return ui.paint.controlHeight(wf.brush());
}
pub fn draw(r: wf.Rect, items: []const Item, selected: usize, state: *State) void {
    ui.paint.tabStrip(wf.brush(), r, items, selected, state);
}
/// The strip in the window's header (`wf.drawChromeHeader`): the header's
/// look, and the part of it the tabs take claimed from the frame, so a
/// press on a tab is the window's and one on the empty rest drags it.
pub fn drawInHeader(r: wf.Rect, items: []const Item, selected: usize, state: *State) void {
    ui.paint.tabStripAs(wf.brush(), r, items, selected, state, .header);
    wf.holdHeader(.{ .x = r.x, .y = r.y, .w = ui.paint.tabStripUsed(wf.brush(), r, items, state.*), .h = r.h });
}
pub fn hit(r: wf.Rect, items: []const Item, state: State, x: usize, y: usize) Hit {
    return ui.paint.tabStripHit(wf.brush(), r, items, state, x, y);
}
