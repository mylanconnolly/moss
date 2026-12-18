//! The command reference's keeper (build-time host tool).
//!
//! Every command msh can run has a page, docs/commands/NAME.md: what
//! `help NAME` shows inside the system and what the site shows. The
//! prose is written by hand. What a command takes and answers is not:
//! it is the command's signature, which the interpreter checks at
//! every call, read here from the same tables the programs are built
//! with and written into each page's `sig` block. So a page cannot say
//! a command takes what it does not.
//!
//!   cmdref check ROOT   every command has a page; each page's synopsis
//!                       is the signature's; it names every argument;
//!                       it has a summary and examples; no page is for
//!                       a command that is not there. Fails otherwise.
//!   cmdref write ROOT   put the synopses right, start a page for a
//!                       command that has none (marked unwritten, which
//!                       `check` refuses), and write the index
//!                       (docs/commands/README.md) from the pages.
//!
//! Which commands there are is not a list kept here. A family's
//! commands are the names its signature function answers for, found by
//! trying every quoted word in the family's source.

const std = @import("std");
const mshl = @import("mosslib").mshl;
const cmds = @import("cmds");

const Family = struct {
    title: []const u8,
    about: []const u8,
    source: []const u8,
    signature: *const fn ([]const u8) ?mshl.Signature,
};

fn builtinSig(name: []const u8) ?mshl.Signature {
    // `use` is the language's too, but reads a file: with the rest.
    return mshl.builtinSignature(name);
}

const families = [_]Family{
    .{ .title = "The language's own", .about = "Part of msh itself: they work anywhere a script runs, and reach nothing outside it. [The msh language](../msh.md) is the guide to them.", .source = "lib/mshl.zig", .signature = builtinSig },
    .{ .title = "The shell", .about = "Answered by the interactive shell itself: help, what is running, programs, and sharing between users.", .source = "user/shellsigs.zig", .signature = cmds.shellsigs.signature },
    .{ .title = "Files", .about = "The filesystem, through the view of it the program was given.", .source = "user/fscmds.zig", .signature = cmds.fscmds.signature },
    .{ .title = "The system", .about = "The machine: time, sensors, firmware, USB, power.", .source = "user/syscmds.zig", .signature = cmds.syscmds.signature },
    .{ .title = "Programs, units and updates", .about = "Starting and talking to other programs, the system's units, installing and updating.", .source = "user/workcmds.zig", .signature = cmds.workcmds.signature },
    .{ .title = "The network", .about = "Sockets, names, interfaces and Wi-Fi, through the network view the program was given.", .source = "user/netcmds.zig", .signature = cmds.netcmds.signature },
    .{ .title = "TLS", .about = "Encrypted connections.", .source = "user/tlscmds.zig", .signature = cmds.tlscmds.signature },
    .{ .title = "HTTP", .about = "Fetching from and serving the web.", .source = "user/httpcmds.zig", .signature = cmds.httpcmds.signature },
    .{ .title = "The fabric", .about = "Other moss machines pooled with this one.", .source = "user/fabcmds.zig", .signature = cmds.fabcmds.signature },
    .{ .title = "Web pages", .about = "Reading HTML, and rendering a page in a sandbox.", .source = "user/webcmds.zig", .signature = cmds.webcmds.signature },
    .{ .title = "Web pages", .about = "", .source = "user/webrender.zig", .signature = cmds.webrender.signature },
    .{ .title = "Web pages", .about = "", .source = "user/urlcmds.zig", .signature = cmds.urlcmds.signature },
    .{ .title = "JavaScript", .about = "Running a script in a sandbox.", .source = "user/jscmds.zig", .signature = cmds.jscmds.signature },
    .{ .title = "Windows and the display", .about = "For a script that has a display: a window from a description, and the screen.", .source = "user/guicmds.zig", .signature = cmds.guicmds.signature },
    .{ .title = "Documents", .about = "The Open and Save dialogs.", .source = "user/pickcmds.zig", .signature = cmds.pickcmds.signature },
    .{ .title = "Help", .about = "For the Help application: the documentation that ships with the system.", .source = "user/helpcmds.zig", .signature = cmds.helpcmds.signature },
    .{ .title = "Arithmetic", .about = "Sums worked out exactly, with fractions of whole numbers of any size and no rounding on the way, and exact numbers for a script. [Exact arithmetic](../arithmetic.md) is the guide to them.", .source = "user/calccmds.zig", .signature = cmds.calccmds.signature },
    .{ .title = "Arithmetic", .about = "", .source = "lib/mshexact.zig", .signature = cmds.calccmds.signature },
    .{ .title = "Users", .about = "The machine's accounts, from a session: an administrator's may add, change and remove users; anyone's may list itself and change its own passphrase.", .source = "user/acctcmds.zig", .signature = cmds.acctcmds.signature },
    .{ .title = "Accounts and sessions", .about = "For the login screen and the first-boot setup: signing in and making the first account.", .source = "user/sesscmds.zig", .signature = cmds.sesscmds.signature },
    .{ .title = "System settings", .about = "The system's layer of settings.", .source = "user/confcmds.zig", .signature = cmds.confcmds.signature },
    .{ .title = "Language and region", .about = "Numbers, dates and money written the way a locale writes them.", .source = "user/localecmds.zig", .signature = cmds.localecmds.signature },
    .{ .title = "Keyboard", .about = "The session's keyboard layouts, repeat, Compose key and accessibility filters.", .source = "user/keyboardcmds.zig", .signature = cmds.keyboardcmds.signature },
    .{ .title = "Notices", .about = "Notices to the user, through the session's notice service: posting and waiting for an answer, the control end the top bar holds, and the preferences end Settings holds. [Notices](../notices.md) is the guide to them.", .source = "user/noticecmds.zig", .signature = cmds.noticecmds.signature },
    .{ .title = "Known-bad sites", .about = "The machine's lists of known-bad sites, through the list service: asking whether a host or URL is on one, the lists' state, and on the control end an administrator holds, turning lists on and off, adding one's own and updating now. [Known-bad sites](../sitecheck.md) is the guide to them.", .source = "user/sitecmds.zig", .signature = cmds.sitecmds.signature },
};

const Command = struct { name: []const u8, family: usize, synopsis: []const u8, sig: ?mshl.Signature };

/// Commands that are functions a script defines: the system shell's
/// startup script sources them, so at its prompt they are commands
/// like any other. A script's function has parameters and no declared
/// shapes, so its synopsis is its `def` line.
const Scripted = struct { name: []const u8, file: []const u8 };
const scripted_title = "Updating and restarting";
const scripted_about = "Functions the system shell defines when it starts (boot/conf/msh/update.msh), built on the commands above.";
const scripted = [_]Scripted{
    .{ .name = "update-server", .file = "boot/conf/msh/update.msh" },
    .{ .name = "update-check", .file = "boot/conf/msh/update.msh" },
    .{ .name = "update", .file = "boot/conf/msh/update.msh" },
    .{ .name = "update-now", .file = "boot/conf/msh/update.msh" },
    .{ .name = "restart-with", .file = "boot/conf/msh/update.msh" },
};

const unwritten = "(not written yet)";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |arg| try args.append(a, try a.dupe(u8, arg));
    if (args.items.len != 3 or !(std.mem.eql(u8, args.items[1], "check") or std.mem.eql(u8, args.items[1], "write"))) {
        std.debug.print("usage: cmdref check|write REPOSITORY\n", .{});
        return 2;
    }
    const writing = std.mem.eql(u8, args.items[1], "write");
    var root = try std.Io.Dir.cwd().openDir(io, args.items[2], .{});
    defer root.close(io);

    // Every command: each family's source is searched for quoted words,
    // and a word its signature function answers for is a command.
    var commands: std.ArrayList(Command) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (families, 0..) |fam, fi| {
        const src = try root.readFileAlloc(io, fam.source, a, .limited(8 << 20));
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, src, i, '"')) |open| {
            const close = std.mem.indexOfScalarPos(u8, src, open + 1, '"') orelse break;
            i = close + 1;
            const word = src[open + 1 .. close];
            if (!isName(word) or seen.contains(word)) continue;
            const sig = fam.signature(word) orelse continue;
            try seen.put(a, word, {});
            try commands.append(a, .{ .name = word, .family = fi, .synopsis = try synopsis(a, word, sig), .sig = sig });
        }
    }
    // `where` takes an expression, not arguments, so it has no
    // signature; it is a command all the same.
    try seen.put(a, "where", {});
    try commands.append(a, .{ .name = "where", .family = 0, .synopsis = "where CONDITION (input: list | table)\n    -> list | table", .sig = null });
    for (scripted) |sc| {
        const src = try root.readFileAlloc(io, sc.file, a, .limited(1 << 20));
        const head = try std.fmt.allocPrint(a, "\ndef {s} ", .{sc.name});
        const at = std.mem.indexOf(u8, src, head) orelse {
            std.debug.print("{s} does not define `{s}`\n", .{ sc.file, sc.name });
            return 1;
        };
        const line = src[at + 5 .. std.mem.indexOfScalarPos(u8, src, at + 1, '\n').?];
        const brace = std.mem.indexOfScalar(u8, line, '{') orelse line.len;
        try seen.put(a, sc.name, {});
        try commands.append(a, .{
            .name = sc.name,
            .family = families.len,
            .synopsis = try std.fmt.allocPrint(a, "{s}\n    -> ok string | err string", .{std.mem.trim(u8, line[0..brace], " ")}),
            .sig = null,
        });
    }
    std.mem.sort(Command, commands.items, {}, struct {
        fn before(_: void, x: Command, y: Command) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.before);

    root.createDirPath(io, "docs/commands") catch {};
    var dir = try root.openDir(io, "docs/commands", .{ .iterate = true });
    defer dir.close(io);

    var wrong: usize = 0;
    var summaries = try a.alloc([]const u8, commands.items.len);
    for (commands.items, 0..) |c, ci| {
        const file = try std.fmt.allocPrint(a, "{s}.md", .{c.name});
        const have = dir.readFileAlloc(io, file, a, .limited(1 << 20)) catch null;
        summaries[ci] = unwritten;
        if (have == null) {
            if (!writing) {
                std.debug.print("docs/commands/{s}: no page for the command `{s}`\n", .{ file, c.name });
                wrong += 1;
                continue;
            }
            try dir.writeFile(io, .{ .sub_path = file, .data = try skeleton(a, c) });
            continue;
        }
        var page = have.?;
        // The synopsis: the `sig` block's body is the signature's.
        const block = sigBlock(page);
        if (block == null) {
            std.debug.print("docs/commands/{s}: no `sig` block\n", .{file});
            wrong += 1;
        } else if (!std.mem.eql(u8, page[block.?.from..block.?.to], c.synopsis)) {
            if (writing) {
                page = try std.mem.concat(a, u8, &.{ page[0..block.?.from], c.synopsis, page[block.?.to..] });
                try dir.writeFile(io, .{ .sub_path = file, .data = page });
            } else {
                std.debug.print("docs/commands/{s}: the synopsis is not the command's signature; it should read\n{s}\n(`zig build cmdref` writes it)\n", .{ file, c.synopsis });
                wrong += 1;
            }
        }
        const head = try std.fmt.allocPrint(a, "# {s}\n", .{c.name});
        if (!std.mem.startsWith(u8, page, head)) {
            std.debug.print("docs/commands/{s}: the page does not begin `# {s}`\n", .{ file, c.name });
            wrong += 1;
        }
        const summary = summaryOf(page);
        summaries[ci] = summary;
        if (summary.len == 0 or std.mem.indexOf(u8, page, unwritten) != null) {
            if (!writing) {
                std.debug.print("docs/commands/{s}: not written yet\n", .{file});
                wrong += 1;
            }
            summaries[ci] = unwritten;
        }
        if (std.mem.indexOf(u8, page, "\n## Examples\n") == null) {
            std.debug.print("docs/commands/{s}: no `## Examples`\n", .{file});
            wrong += 1;
        }
        if (c.sig) |sig| for (sig.params) |p| {
            const q = try std.fmt.allocPrint(a, "`{s}`", .{p.name});
            if (std.mem.indexOf(u8, page, q) == null and std.mem.indexOf(u8, page, unwritten) == null) {
                std.debug.print("docs/commands/{s}: does not say what `{s}` is\n", .{ file, p.name });
                wrong += 1;
            }
        };
    }

    // No page for a command that is not there.
    var walk = dir.iterate();
    while (try walk.next(io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".md") or std.mem.eql(u8, e.name, "README.md")) continue;
        if (!seen.contains(e.name[0 .. e.name.len - 3])) {
            std.debug.print("docs/commands/{s}: no command is called that\n", .{e.name});
            wrong += 1;
        }
    }

    // `help NAME` is a command's page before it is a page of the guide:
    // no guide page may have a command's name.
    {
        var docs = try root.openDir(io, "docs", .{ .iterate = true });
        defer docs.close(io);
        var pages = docs.iterate();
        while (try pages.next(io)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".md")) continue;
            if (seen.contains(e.name[0 .. e.name.len - 3])) {
                std.debug.print("docs/{s} has the name of a command, whose page `help` would show in its place; rename it\n", .{e.name});
                wrong += 1;
            }
        }
    }

    // The index, from the pages.
    var index: std.ArrayList(u8) = .empty;
    try index.appendSlice(a,
        \\# Commands
        \\
        \\Every command msh can run, each with a page of its own. Inside
        \\moss, `help NAME` shows the same page.
        \\
        \\A command is not part of the language. It is supplied by the
        \\program running the script, and stands on something that program
        \\was given: a view of the filesystem, a network view, a display. A
        \\script run without it does not have the command. Each page says
        \\what its command needs.
        \\
        \\What a command takes and answers is its **signature**, shown on
        \\its page as the interpreter checks it: arguments in brackets (a
        \\`?` marks one that may be left out), what it takes from a pipe
        \\as `(input: ...)`, and what it answers after `->`. The shapes
        \\are explained in [Shapes](../msh-shapes.md).
        \\
        \\This page is made from the others by `zig build cmdref`.
        \\
    );
    var said: [families.len]bool = @splat(false);
    for (families, 0..) |fam, fi| {
        // Two sources may share a title: one section.
        var first = fi;
        for (families[0..fi], 0..) |earlier, ei| {
            if (std.mem.eql(u8, earlier.title, fam.title)) {
                first = ei;
                break;
            }
        }
        if (said[first]) continue;
        said[first] = true;
        try index.appendSlice(a, "\n## ");
        try index.appendSlice(a, fam.title);
        try index.appendSlice(a, "\n\n");
        if (fam.about.len != 0) {
            try index.appendSlice(a, fam.about);
            try index.appendSlice(a, "\n\n");
        }
        try index.appendSlice(a, "| Command | What it does |\n|---|---|\n");
        for (commands.items, 0..) |c, ci| {
            if (c.family >= families.len or !std.mem.eql(u8, families[c.family].title, fam.title)) continue;
            try index.appendSlice(a, try std.fmt.allocPrint(a, "| [`{s}`]({s}.md) | {s} |\n", .{ c.name, c.name, summaries[ci] }));
        }
    }
    try index.appendSlice(a, "\n## " ++ scripted_title ++ "\n\n" ++ scripted_about ++ "\n\n| Command | What it does |\n|---|---|\n");
    for (commands.items, 0..) |c, ci| {
        if (c.family != families.len) continue;
        try index.appendSlice(a, try std.fmt.allocPrint(a, "| [`{s}`]({s}.md) | {s} |\n", .{ c.name, c.name, summaries[ci] }));
    }
    const want = index.items;
    const got = dir.readFileAlloc(io, "README.md", a, .limited(1 << 20)) catch "";
    if (!std.mem.eql(u8, want, got)) {
        if (writing) {
            try dir.writeFile(io, .{ .sub_path = "README.md", .data = want });
        } else {
            std.debug.print("docs/commands/README.md is not what the pages make it (`zig build cmdref` writes it)\n", .{});
            wrong += 1;
        }
    }

    // The same index as data, for completion (lib/complete.zig): every
    // command's family and summary, read from the pages above and
    // nowhere else, so the shell, the Editor and mshls describe a
    // command in the words its page does.
    {
        var titles: std.ArrayList([]const u8) = .empty;
        var title_of: [families.len + 1]u8 = undefined;
        for (families, 0..) |fam, fi| {
            const at = for (titles.items, 0..) |t, ti| {
                if (std.mem.eql(u8, t, fam.title)) break ti;
            } else blk: {
                try titles.append(a, fam.title);
                break :blk titles.items.len - 1;
            };
            title_of[fi] = @intCast(at);
        }
        try titles.append(a, scripted_title);
        title_of[families.len] = @intCast(titles.items.len - 1);
        var data: std.ArrayList(u8) = .empty;
        try data.appendSlice(a,
            \\//! Every command msh can run, its family and its one-line summary,
            \\//! as docs/commands/ says them: written by `zig build cmdref` from
            \\//! the pages (the summary is a page's first line of prose) and
            \\//! checked by `zig build cmdref-check`. Do not edit: edit the page.
            \\//! What reads it: completion (lib/complete.zig), for the Editor,
            \\//! the shell and mshls.
            \\
            \\pub const Entry = struct { name: []const u8, family: u8, summary: []const u8 };
            \\
            \\/// The families, in the order the index lists them.
            \\pub const families = [_][]const u8{
            \\
        );
        for (titles.items) |t| try data.appendSlice(a, try std.fmt.allocPrint(a, "    \"{s}\",\n", .{t}));
        try data.appendSlice(a, "};\n\n/// By name.\npub const commands = [_]Entry{\n");
        for (commands.items, 0..) |c, ci| {
            var plain: std.ArrayList(u8) = .empty;
            for (summaries[ci]) |ch| switch (ch) {
                '`' => {},
                '"', '\\' => {
                    try plain.append(a, '\\');
                    try plain.append(a, ch);
                },
                else => try plain.append(a, ch),
            };
            try data.appendSlice(a, try std.fmt.allocPrint(a, "    .{{ .name = \"{s}\", .family = {d}, .summary = \"{s}\" }},\n", .{ c.name, title_of[c.family], plain.items }));
        }
        try data.appendSlice(a, "};\n");
        // The language's own words that are not commands (`let`, `if`,
        // `and`, `true` ...): from the one table that says each in a
        // line, docs/msh.md's "Every built-in, in one table".
        try data.appendSlice(a,
            \\
            \\pub const Form = struct { name: []const u8, kind: []const u8, summary: []const u8 };
            \\
            \\/// The language's words that are not commands, as docs/msh.md's
            \\/// table of built-ins says them.
            \\pub const forms = [_]Form{
            \\
        );
        {
            const guide = try root.readFileAlloc(io, "docs/msh.md", a, .limited(1 << 20));
            const head = "\n## Every built-in, in one table\n";
            const from = (std.mem.indexOf(u8, guide, head) orelse {
                std.debug.print("docs/msh.md has no `## Every built-in, in one table`\n", .{});
                return 1;
            }) + head.len;
            const to = std.mem.indexOfPos(u8, guide, from, "\n## ") orelse guide.len;
            var rows = std.mem.splitScalar(u8, guide[from..to], '\n');
            var nforms: usize = 0;
            while (rows.next()) |row| {
                if (!std.mem.startsWith(u8, row, "| `")) continue;
                var cells = std.mem.splitSequence(u8, row[2..], " | ");
                const names = cells.next() orelse continue;
                const kind = cells.next() orelse continue;
                const line = std.mem.trimEnd(u8, cells.rest(), " |");
                var prose: std.ArrayList(u8) = .empty;
                var i: usize = 0;
                while (i < line.len) : (i += 1) {
                    const ch = line[i];
                    if (ch == '`') continue;
                    // `[text](link)` is its text.
                    if (ch == '[') if (std.mem.indexOfScalarPos(u8, line, i, ']')) |close| if (close + 1 < line.len and line[close + 1] == '(') {
                        const end = std.mem.indexOfScalarPos(u8, line, close, ')') orelse line.len;
                        try prose.appendSlice(a, line[i + 1 .. close]);
                        i = end;
                        continue;
                    };
                    if (ch == '"' or ch == '\\') try prose.append(a, '\\');
                    try prose.append(a, ch);
                }
                const summary = std.mem.trim(u8, prose.items, " ");
                var words = std.mem.splitSequence(u8, names, ", ");
                while (words.next()) |quoted| {
                    const w = std.mem.trim(u8, quoted, "`");
                    if (!isName(w) or seen.contains(w)) continue;
                    try data.appendSlice(a, try std.fmt.allocPrint(a, "    .{{ .name = \"{s}\", .kind = \"{s}\", .summary = \"{s}\" }},\n", .{ w, kind, summary }));
                    nforms += 1;
                }
            }
            if (nforms == 0) {
                std.debug.print("docs/msh.md's table of built-ins gave no words\n", .{});
                return 1;
            }
        }
        try data.appendSlice(a, "};\n");
        const have_data = root.readFileAlloc(io, "lib/cmdindex.zig", a, .limited(1 << 20)) catch "";
        if (!std.mem.eql(u8, have_data, data.items)) {
            if (writing) {
                try root.writeFile(io, .{ .sub_path = "lib/cmdindex.zig", .data = data.items });
            } else {
                std.debug.print("lib/cmdindex.zig is not what the pages make it (`zig build cmdref` writes it)\n", .{});
                wrong += 1;
            }
        }
    }

    if (wrong != 0) {
        std.debug.print("cmdref: {d} thing(s) wrong in the command reference\n", .{wrong});
        return 1;
    }
    std.debug.print("cmdref: {d} commands, each with its page\n", .{commands.items.len});
    return 0;
}

fn isName(w: []const u8) bool {
    if (w.len == 0 or w.len > 32 or !std.ascii.isLower(w[0])) return false;
    for (w) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

/// A signature as a page shows it: the call on one line, the answer on
/// the next.
fn synopsis(a: std.mem.Allocator, name: []const u8, sig: mshl.Signature) ![]const u8 {
    const line = try mshl.signatureText(a, name, sig);
    const arrow = std.mem.indexOf(u8, line, " -> ") orelse return line;
    return std.fmt.allocPrint(a, "{s}\n    -> {s}", .{ line[0..arrow], line[arrow + 4 ..] });
}

/// The body of a page's ```sig block, as offsets into the page.
fn sigBlock(page: []const u8) ?struct { from: usize, to: usize } {
    const open = "```sig\n";
    const at = std.mem.indexOf(u8, page, open) orelse return null;
    const from = at + open.len;
    const end = std.mem.indexOfPos(u8, page, from, "\n```") orelse return null;
    return .{ .from = from, .to = end };
}

/// A page's summary: its first line of prose, after the heading.
fn summaryOf(page: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, page, '\n');
    _ = lines.next();
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " ");
        if (t.len == 0) continue;
        if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "#")) return "";
        return t;
    }
    return "";
}

fn skeleton(a: std.mem.Allocator, c: Command) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\# {s}
        \\
        \\{s}
        \\
        \\```sig
        \\{s}
        \\```
        \\
        \\## Examples
        \\
    , .{ c.name, unwritten, c.synopsis });
}
