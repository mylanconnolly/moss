//! Files-to-Editor handoff. The selected parent view goes only to the broker;
//! the Editor receives a selected-document endpoint, never directory access.
const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const fs = @import("fsclient.zig");
const Document = @import("document.zig").Client;
/// Where a kind of file goes: the broker it is offered through, the
/// unit that is started for it and the window that is brought forward.
const Target = struct {
    broker: *u64,
    unit: []const u8,
    window: []const u8,
    app: []const u8,
    too_large: []const u8,
    not_file: []const u8,
};
const editor = Target{ .broker = &picker, .unit = "medit", .window = "Editor", .app = "Editor", .too_large = "This file is too large for Editor (256 KiB maximum).", .not_file = "Choose a regular text file." };
const viewer = Target{ .broker = &pictures, .unit = "pictures", .window = "Pictures", .app = "Pictures", .too_large = "This picture is too large to open (48 MB maximum).", .not_file = "Choose a picture file." };
var picker: u64 = 0;
var pictures: u64 = 0;
var supervisor: u64 = 0;
var display: u64 = 0;
/// The host's log: a refused handoff says why here, since the message
/// the window shows is not in any log.
pub var log_h: u64 = 0;
pub fn setup(p: u64, init: u64, screen: u64) void {
    picker = p;
    supervisor = init;
    display = screen;
}
/// The picture broker, for a host that was given one.
pub fn setupPictures(p: u64) void {
    pictures = p;
}
fn refused(why: []const u8) []const u8 {
    var l: [128]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&l, "handoff: refused: {s}", .{why}) catch "handoff: refused");
    return why;
}
fn failed(t: *const Target, e: anyerror) []const u8 {
    var l: [128]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&l, "handoff: refused ({s}): {s}", .{ @errorName(e), message(t, e) }) catch "handoff: refused");
    return message(t, e);
}
fn message(t: *const Target, err: anyerror) []const u8 {
    return switch (err) {
        // Whatever its size: a picture, an archive or a program is not
        // "too large for Editor" (editorfile.headIsText).
        error.NotText => "This file is not text, and nothing here opens its kind.",
        error.NotPicture => "This file is not a PNG, JPEG or GIF picture.",
        error.FileTooLarge => t.too_large,
        error.FileNotFound => "This file is no longer available.",
        error.NotFile => t.not_file,
        error.OutOfMemory, error.DocumentBusy => "Not enough resources to open another document. Close a tab and try again.",
        else => "The document could not be opened. Your files have not changed.",
    };
}
/// A text file to the Editor.
pub fn open(chan: u64, buf: [*]u8, path: []const u8) ?[]const u8 {
    return send(&editor, chan, buf, path);
}
/// A picture to the viewer.
pub fn view(chan: u64, buf: [*]u8, path: []const u8) ?[]const u8 {
    return send(&viewer, chan, buf, path);
}
var said: [96]u8 = undefined;
fn send(t: *const Target, chan: u64, buf: [*]u8, path: []const u8) ?[]const u8 {
    const broker = t.broker.*;
    if (broker == 0 or supervisor == 0) return std.fmt.bufPrint(&said, "Opening in {s} is unavailable in this session.", .{t.app}) catch "Opening is unavailable in this session.";
    if (path.len == 0 or path.len > 256) return "Choose a file within this view.";
    const cut = std.mem.lastIndexOfScalar(u8, path, '/');
    const parent = if (cut) |i| path[0..i] else "";
    const name = if (cut) |i| path[i + 1 ..] else path;
    if (name.len == 0) return t.not_file;
    // Derivation preserves inherited read-only and revocation restrictions.
    // Its independent buffer also prevents interference with Files' listing.
    const selected_view = fs.fsDerive(chan, buf, parent, false) orelse return refused("This folder is no longer available.");
    defer _ = usys.capDrop(selected_view);
    var sender = Document.init(broker) catch |e| return failed(t, e);
    defer sender.deinit();
    const ticket = sender.offer(selected_view, name) catch |e| return failed(t, e);
    var committed = false;
    defer if (!committed) sender.cancelOffer(ticket);
    const name_words = shared.strToWords(t.unit);
    const launched = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, supervisor, .{ .connect_named = .{ .a = name_words[0], .b = name_words[1] } }, 0)) {
        .ok => |r| blk: {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            if (r.rep != .connected) {
                var l: [96]u8 = undefined;
                _ = usys.warn(log_h, std.fmt.bufPrint(&l, "handoff: init answered {t} for unit {s}", .{ r.rep, t.unit }) catch "handoff: init refused");
            }
            break :blk r.rep == .connected;
        },
        .err => |e| blk: {
            var l: [96]u8 = undefined;
            _ = usys.warn(log_h, std.fmt.bufPrint(&l, "handoff: init could not be asked for unit {s} ({t})", .{ t.unit, e }) catch "handoff: init unreachable");
            break :blk false;
        },
    };
    if (!launched) return refused(std.fmt.bufPrint(&said, "{s} could not start. Close an application and try again.", .{t.app}) catch "The application could not start.");
    sender.enqueue(ticket) catch |e| return failed(t, e);
    committed = true;
    if (display != 0) {
        const title = shared.strToWords(t.window);
        _ = usys.callTyped(shared.GpuReq, shared.GpuResp, display, .{ .restore_titled = .{ .a = title[0], .b = title[1] } }, 0);
    }
    return null;
}
