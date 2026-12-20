//! The page domain's event loop, as a policy: what the serve loop does
//! next, given what work it has. The page is one thread, so it can only
//! take input between tasks; this decides that it always does. The loop
//! (`user/webpage.zig`'s `serve`) asks `next`, does what it says and
//! reports back (`polled`, `rendered`, `ranTask`); the decisions are here
//! so the order is host-tested and the domain's loop is a switch.
//!
//! HTML's processing model (§8.1.7.3) runs one task a turn, then the
//! microtask checkpoint, then, when a rendering opportunity has come,
//! "update the rendering" (§8.1.7.3 step 14ff: the resize and scroll
//! steps, animation frame callbacks, style, layout, the observers,
//! paint), and offers idle time to `requestIdleCallback` (§8.1.7.3 step
//! 16, requestIdleCallback §5) when nothing else waits. A browser keeps
//! input apart as a task source it prefers. Here, a turn is:
//!
//!   1. input: the host's queue is looked at (`poll`) after every task
//!      and drained before anything else — a scroll or a click never
//!      waits behind more than the one task running when it came;
//!   2. rendering: when the document changed and a frame is due — at
//!      most every `frame_ms`, or twice what the last rendering cost
//!      when that is longer, so a page whose layout costs 300 ms is not
//!      laid out after every 16 ms task — style, layout and paint;
//!   3. one slice of tasks: one task of the document's load (a deferred
//!      script, `DOMContentLoaded`, `load`: each its own), or the timers,
//!      messages and inserted scripts due now within a frame's budget
//!      (`script.Page.runDueUntil`), or a frame's worth of pictures;
//!   4. idle: `requestIdleCallback`s, when no input, task or rendering
//!      waits, until the next timer or 50 ms on.
//!
//! Between 2 and 3, the tile's missing rows (`overdraw`): what the
//! window shows when it scrolls without the page, painted before a task
//! starts and before the loop waits.
//!
//! The load's own order after the first paint: web fonts (the text
//! reflows once, early), pictures in the view (decoded within a frame's
//! budget a turn, nearest first), the deferred scripts one task each,
//! `DOMContentLoaded`, `load`, then pictures near the view.
const std = @import("std");

/// A frame at 60 Hz, rounded down: a slice of tasks or pictures runs at
/// most this long before the loop looks for input and renders.
pub const frame_ms: u64 = 16;
/// An idle period is at most this long (requestIdleCallback §5: 50 ms,
/// so a user's input is answered within 100 ms).
pub const idle_ms: u64 = 50;

/// What the page has left to do, as the loop sees it at a turn.
pub const Work = struct {
    /// The load's web fonts are not loaded yet.
    fonts: bool = false,
    /// Pictures in the view not yet decoded (during a load).
    pictures_in_view: bool = false,
    /// Tasks of the document's load: deferred scripts, DOMContentLoaded,
    /// load (`script.Page.runLoadTask`).
    load_tasks: bool = false,
    /// Timers, messages, inserted scripts due now.
    tasks_due: bool = false,
    /// Pictures near the view not yet decoded (during a load).
    pictures_near: bool = false,
    /// The document changed since the screen was painted from it.
    render_owed: bool = false,
    /// `requestIdleCallback`s wait.
    idle_wanted: bool = false,
    /// The tile's rows above and below the viewport are not all painted
    /// (`web.scroll.Overdraw`): the window could not scroll into them
    /// without the page.
    overdraw: bool = false,
    /// Animation frame callbacks wait for the next rendering opportunity
    /// (they run in it, before style and layout: `render`).
    frames: bool = false,
    /// The page's observers want an update: a layout or a scroll since
    /// the last, or an `observe`. They are updated in the rendering, once
    /// a frame, not after every command (Intersection Observer §3.2.8 and
    /// Resize Observer run in HTML's "update the rendering").
    observers: bool = false,

    /// Some task or slice of the load waits: the loop must not block.
    pub fn busy(w: Work) bool {
        return w.fonts or w.pictures_in_view or w.load_tasks or w.tasks_due or w.pictures_near or w.overdraw;
    }
};

pub const Action = enum {
    /// Ask the host for a command without waiting (`PageReq.poll`).
    poll,
    /// Nothing to do: wait for the host's next command (`PageReq.next`).
    wait,
    /// Style, layout and paint what changed.
    render,
    /// Paint the tile's missing rows: before a task starts (a long one
    /// is when the window scrolls without the page) and before waiting.
    overdraw,
    fonts,
    pictures,
    load_task,
    tasks,
    idle,
};

pub const Loop = struct {
    /// The host's queue was found empty since the last task or render:
    /// the turn may go on to work.
    polled: bool = false,
    last_render_ms: u64 = 0,
    /// What the last rendering cost (ms).
    render_cost_ms: u64 = 0,
    /// When the host's commands began to come one after another with no
    /// task or rendering between (null: the last poll found none). A
    /// stream of input — the pointer moving over a busy page — served a
    /// frame's worth gives way to one turn of the page's own work: input
    /// first, but not input only (the board's timers and inserted
    /// scripts waited behind pointer moves, 2026-12-20). Browsers deliver
    /// such input once a frame for the same reason.
    input_since: ?u64 = null,

    /// A rendering opportunity: a frame since the last, or twice the
    /// last one's cost if longer — never more than half the page's time
    /// spent laying out while its scripts run.
    pub fn frameDue(l: *const Loop, now: u64) bool {
        return now -| l.last_render_ms >= @max(frame_ms, 2 * l.render_cost_ms);
    }

    pub fn next(l: *const Loop, w: Work, now: u64) Action {
        const busy = w.busy() or w.idle_wanted;
        // Input first: the queue is looked at before any work — unless
        // commands have come one after another for a frame, when one
        // turn of work goes first.
        const streak = if (l.input_since) |s| now -| s >= frame_ms else false;
        const owed = w.render_owed or w.observers;
        if (!l.polled and !(streak and (w.busy() or owed or w.frames))) return if (busy or owed) .poll else .wait;
        // A frame, when due — or now, when nothing else would run first.
        if ((owed or w.frames) and l.frameDue(now)) return .render;
        // (Observers alone wait for the frame: the host wakes the page.)
        if (w.render_owed and !w.busy()) return .render;
        // The tile's sides before any task: a frame owed but not due yet
        // must not starve them (on a live site a timer or a picture damages
        // a frame every turn, and the sides were never filled: the board,
        // 2026-12-18, "0 fills").
        if (w.overdraw) return .overdraw;
        if (w.fonts) return .fonts;
        if (w.pictures_in_view) return .pictures;
        if (w.load_tasks) return .load_task;
        if (w.tasks_due) return .tasks;
        if (w.pictures_near) return .pictures;
        if (w.idle_wanted) return .idle;
        return .wait;
    }

    /// The host's queue was looked at: `got` when it held a command (the
    /// loop serves it and looks again).
    pub fn polledQueue(l: *Loop, got: bool, now: u64) void {
        l.polled = !got;
        if (!got) l.input_since = null else if (l.input_since == null) l.input_since = now;
    }

    /// A command came in answer to `wait`.
    pub fn waited(l: *Loop) void {
        l.polled = false;
    }

    /// A rendering ran (it took time: input is looked for again).
    pub fn rendered(l: *Loop, now: u64, cost_ms: u64) void {
        l.last_render_ms = now;
        l.render_cost_ms = cost_ms;
        l.polled = false;
        l.input_since = null;
    }

    /// A task or a slice ran: input is looked for again before the next.
    pub fn ranTask(l: *Loop) void {
        l.polled = false;
        l.input_since = null;
    }
};

/// The turns a loop takes over a scripted world, for the tests: each
/// action is appended to `out` as a letter (p poll, w wait, r render,
/// f fonts, i pictures, s load task, t tasks, d idle) until `max`.
const Sim = struct {
    loop: Loop = .{},
    work: Work = .{},
    now: u64 = 0,
    load_left: usize = 0,
    /// Input arrives at the poll after this many load tasks (null: none).
    input_after: ?usize = null,
    tasks_run: usize = 0,
    input_served_after: ?usize = null,
    out: [64]u8 = undefined,
    n: usize = 0,

    fn run(s: *Sim, max: usize) []const u8 {
        while (s.n < max) {
            const a = s.loop.next(s.work, s.now);
            s.out[s.n] = switch (a) {
                .poll => 'p',
                .wait => 'w',
                .render => 'r',
                .overdraw => 'o',
                .fonts => 'f',
                .pictures => 'i',
                .load_task => 's',
                .tasks => 't',
                .idle => 'd',
            };
            s.n += 1;
            switch (a) {
                .poll => {
                    const got = s.input_after != null and s.tasks_run >= s.input_after.? and s.input_served_after == null;
                    if (got) s.input_served_after = s.tasks_run;
                    s.loop.polledQueue(got, s.now);
                },
                .wait => return s.out[0..s.n],
                .render => {
                    s.work.render_owed = false;
                    s.now += 5;
                    s.loop.rendered(s.now, 5);
                },
                .fonts => {
                    s.work.fonts = false;
                    s.work.render_owed = true;
                    s.now += 2;
                    s.loop.ranTask();
                },
                .pictures => {
                    s.work.pictures_in_view = false;
                    s.work.pictures_near = false;
                    s.work.render_owed = true;
                    s.now += frame_ms;
                    s.loop.ranTask();
                },
                .load_task => {
                    // A long script: a second each.
                    s.load_left -= 1;
                    s.tasks_run += 1;
                    s.work.load_tasks = s.load_left > 0;
                    s.work.render_owed = true;
                    s.now += 1000;
                    s.loop.ranTask();
                },
                .tasks => {
                    s.work.tasks_due = false;
                    s.now += frame_ms;
                    s.loop.ranTask();
                },
                .idle => {
                    s.work.idle_wanted = false;
                    s.loop.ranTask();
                },
                .overdraw => {
                    s.work.overdraw = false;
                    s.loop.ranTask();
                },
            }
        }
        return s.out[0..s.n];
    }
};

test "eventloop: input is looked for between every two deferred scripts" {
    var s: Sim = .{ .load_left = 3, .input_after = 1 };
    s.work.load_tasks = true;
    const seq = s.run(40);
    // poll, a script, then the input that came during it is served
    // (the poll answers a command; the queue is looked at again) before
    // the frame and the next script; each script is followed by a frame
    // (a second has passed), and the loop waits once all are done.
    try std.testing.expectEqualStrings("pspprpsprpsprw", seq);
    try std.testing.expectEqual(@as(?usize, 1), s.input_served_after);
}

test "eventloop: the load's order after the first paint" {
    var s: Sim = .{ .load_left = 1 };
    s.work = .{ .fonts = true, .pictures_in_view = true, .load_tasks = true, .pictures_near = true };
    s.loop.last_render_ms = 0;
    const seq = s.run(40);
    // Fonts, then (a frame not yet due 2 ms after the first paint) the
    // pictures in view; the frame with both; the deferred script; its
    // frame; the pictures near the view went with the first slice here.
    try std.testing.expectEqualStrings("pfpiprpsprw", seq);
}

test "eventloop: a frame waits for its due time while tasks run, not when they are done" {
    var l: Loop = .{ .polled = true, .last_render_ms = 100, .render_cost_ms = 40 };
    // 50 ms after a rendering that cost 40: not due (80 ms between).
    try std.testing.expectEqual(Action.tasks, l.next(.{ .render_owed = true, .tasks_due = true }, 150));
    try std.testing.expectEqual(Action.render, l.next(.{ .render_owed = true, .tasks_due = true }, 180));
    // Nothing else to do: render at once.
    try std.testing.expectEqual(Action.render, l.next(.{ .render_owed = true }, 101));
    // Idle callbacks only when nothing else waits.
    try std.testing.expectEqual(Action.tasks, l.next(.{ .tasks_due = true, .idle_wanted = true }, 101));
    try std.testing.expectEqual(Action.idle, l.next(.{ .idle_wanted = true }, 101));
    try std.testing.expectEqual(Action.wait, l.next(.{}, 101));
    // Animation frames wait for a frame's time, and render.
    try std.testing.expectEqual(Action.render, l.next(.{ .frames = true }, 180));
    try std.testing.expectEqual(Action.wait, l.next(.{ .frames = true }, 101));
    // The tile is painted before a task starts, after the frame.
    try std.testing.expectEqual(Action.overdraw, l.next(.{ .overdraw = true, .load_tasks = true }, 101));
    try std.testing.expectEqual(Action.render, l.next(.{ .overdraw = true, .render_owed = true, .load_tasks = true }, 300));
    // A frame owed but not due does not keep the sides from being filled.
    try std.testing.expectEqual(Action.overdraw, l.next(.{ .overdraw = true, .render_owed = true, .tasks_due = true }, 110));
    // Before the queue is looked at, nothing runs.
    l.polled = false;
    try std.testing.expectEqual(Action.poll, l.next(.{ .tasks_due = true }, 101));
    try std.testing.expectEqual(Action.wait, l.next(.{}, 101));
}

test "eventloop: a stream of input gives way to the page's own work once a frame" {
    var l: Loop = .{};
    const w: Work = .{ .tasks_due = true };
    var now: u64 = 100;
    // A command at every poll: each served, and the queue looked at again
    // while less than a frame of them has gone by.
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        try std.testing.expectEqual(Action.poll, l.next(w, now));
        l.polledQueue(true, now);
        now += 5;
    }
    // A frame of input: the page's due task runs before the next poll.
    try std.testing.expectEqual(Action.tasks, l.next(w, now));
    l.ranTask();
    try std.testing.expectEqual(Action.poll, l.next(w, now));
    // With nothing of its own to do, the page goes on serving input (it
    // waits for the next command).
    l.polledQueue(true, now);
    now += 20;
    try std.testing.expectEqual(Action.wait, l.next(.{}, now));
    // An empty queue ends the streak.
    l.polledQueue(false, now);
    try std.testing.expectEqual(@as(?u64, null), l.input_since);
}

test "eventloop: the observers are updated in a frame, not after every command" {
    var l: Loop = .{ .polled = true, .last_render_ms = 100, .render_cost_ms = 2 };
    // Owed, the frame not due: nothing else to do, so the loop waits
    // (the page asks the host to wake it at the frame).
    try std.testing.expectEqual(Action.wait, l.next(.{ .observers = true }, 105));
    // Due: a rendering.
    try std.testing.expectEqual(Action.render, l.next(.{ .observers = true }, 116));
    // Owed with a task due, the frame not: the task first.
    try std.testing.expectEqual(Action.tasks, l.next(.{ .observers = true, .tasks_due = true }, 105));
}
