//! What a unit file may say: every key init's `parseUnit` reads
//! (user/init.zig), the kind of value each takes, the closed sets of
//! words some take, the keys of the records nested in one (`give:`,
//! `app:`, `restart:`, `budget:`, `certify:`), and what init does with a
//! value it cannot use. One table for the three that read unit files:
//!
//!   * init reads every key through it: `unitKey(r, .image)` takes only
//!     a name this table has (the names are an enum made from it), and a
//!     comptime check in init (`unread`, over init's own source) fails
//!     its build when the table names a key init never reads;
//!   * the lint (tools/mshlint.zig) and
//!   * the Editor's checker (user/mshcheck.zig) check a unit file against
//!     it (`Reader(mshl).check`) and complete its keys and words
//!     (`Reader(mshl).placeAt`, through lib/complete.zig).
//!
//! It lives in shared/ because what it closes over does: the capability
//! tags (`CapTag`), the images (`ImageId`), the boot profiles, the device
//! kinds and the application metadata keys (apps.zig) are all here, and
//! init, the checker and the lint already import this module. The
//! reading that needs the interpreter is `Reader(mshl)`, made for
//! whichever copy of it the caller has, since one file may belong to
//! only one module (lib/complete.zig's `For(mshl)` is the same).
//!
//! What init does with a value it cannot use is the table's `wrong`:
//! it refuses the whole unit file (an image it does not have), does not
//! make the give (a give whose `tag` is no tag), the give fails when the
//! unit starts (a device kind it does not know), or it reads on as if
//! the value were not there (a `grant` it does not know). A refusal is
//! an error in the Editor and the lint; the rest are warnings: the unit
//! runs, but not as the file says. A key init does not read is ignored
//! by init, without a word, as it always was: the lint and the Editor
//! say so.

const std = @import("std");
const lib = @import("lib.zig");
const apps = @import("apps.zig");

/// The most capabilities one unit file may give (init refuses a unit
/// file with more). 24 since 2026-12-17: the desktop's session manager
/// gave twenty, and the list service's two ends (`sitecheck`) were the
/// twenty-first and second; init keeps this many a unit, ~0.5 KB more
/// for each of its 256.
pub const max_gives = 24;

pub const Kind = enum {
    string,
    number,
    boolean,
    record,
    strings,
    numbers,
    records,
    /// One word, or a list of them (`not_with`).
    string_or_strings,
    /// A number, or `true` for 1 (`drill`).
    number_or_boolean,
    /// A number, or a string (`budget: { cpu: 500 }` or `"50%"`).
    number_or_string,
    /// `true`, or a word (`session: true`, `session: store`).
    boolean_or_string,
    /// Anything: only that the key is there is read (`self:`).
    present,

    pub fn says(k: Kind) []const u8 {
        return switch (k) {
            .string => "a word or a string",
            .number => "a number",
            .boolean => "`true` or `false`",
            .record => "a record `{ ... }`",
            .strings => "a list of words `[ ... ]`",
            .numbers => "a list of numbers `[ ... ]`",
            .records => "a list of records `[ { ... } ]`",
            .string_or_strings => "a word or a list of words",
            .number_or_boolean => "a number or `true`",
            .number_or_string => "a number or a string",
            .boolean_or_string => "`true` or a word",
            .present => "anything",
        };
    }

    /// What one item of a list (or the value itself) is to be.
    pub fn item(k: Kind) Kind {
        return switch (k) {
            .strings, .string_or_strings => .string,
            .numbers => .number,
            .records => .record,
            else => k,
        };
    }

    pub fn isList(k: Kind) bool {
        return k == .strings or k == .numbers or k == .records;
    }
};

/// What init does with a value it cannot use.
pub const Effect = enum {
    /// The unit file is refused: init says "unit file invalid" and the
    /// unit does not exist.
    refused,
    /// The give is not made, without a word.
    dropped,
    /// The give fails when the unit is started (and the unit with it,
    /// unless the give is `optional`).
    fails,
    /// Read as if it were not there.
    ignored,
    /// Kept, but no boot can choose it (`display:`).
    unchosen,

    pub fn says(e: Effect) []const u8 {
        return switch (e) {
            .refused => "init refuses the unit file",
            .dropped => "init does not make this give",
            .fails => "the give fails when the unit starts",
            .ignored => "init ignores it",
            .unchosen => "no boot can choose it",
        };
    }

    /// An error is a unit that is not what it says at all; the rest run.
    pub fn isError(e: Effect) bool {
        return e == .refused or e == .fails;
    }
};

pub const Word = struct { name: []const u8, doc: []const u8 = "" };

/// A closed set of words, and what one of them is ("an image in the
/// boot archive"), for a message and for a completion's line.
pub const Words = struct { what: []const u8, words: []const Word };

/// A value that must also have a form init checks: an IPv4 address
/// (`allow:`), a percentage (`cpu: "50%"`).
pub const Format = enum { any, ipv4, percent };

pub const Key = struct {
    name: []const u8,
    kind: Kind,
    /// One line: what the key does (a completion's line).
    summary: []const u8,
    /// The value, or each word of a list, is one of these.
    words: ?*const Words = null,
    /// A record value's keys (or each record's of a list).
    fields: ?*const Shape = null,
    /// Init refuses the record without it.
    required: bool = false,
    /// What init does when the value is not of `kind`, not one of
    /// `words`, outside `range` or not of `format`.
    wrong: Effect = .ignored,
    range: ?struct { min: i64, max: i64 } = null,
    format: Format = .any,
    /// A give's key read only beside one of these sources (`pin` beside
    /// `unit`); empty: beside any.
    beside: []const []const u8 = &.{},
};

/// A record: its keys, what it is called in a message, and what init
/// does with a key it does not know.
pub const Shape = struct {
    what: []const u8,
    keys: []const Key,
    unknown: Effect = .ignored,

    pub fn find(s: *const Shape, name: []const u8) ?*const Key {
        for (s.keys) |*k| if (std.mem.eql(u8, k.name, name)) return k;
        return null;
    }
};

// ------------------------------------------------------------ the words

fn enumWords(comptime E: type, comptime what: []const u8, comptime skip: []const []const u8, comptime extra: []const Word) Words {
    const names = std.meta.fieldNames(E);
    comptime var out: [names.len + extra.len]Word = undefined;
    comptime var n: usize = 0;
    inline for (names) |name| {
        const skipped = comptime for (skip) |s| {
            if (std.mem.eql(u8, s, name)) break true;
        } else false;
        if (!skipped) {
            out[n] = .{ .name = name, .doc = what };
            n += 1;
        }
    }
    inline for (extra) |w| {
        out[n] = w;
        n += 1;
    }
    const final = out[0..n].*;
    return .{ .what = what, .words = &final };
}

/// `image:`: the boot archive's images (init refuses any other).
pub const images = enumWords(lib.ImageId, "an image in the boot archive", &.{}, &.{});
/// `tag:` and a session's capability by name: the capability tags.
pub const tags = enumWords(lib.CapTag, "a capability tag", &.{}, &.{});
/// `profiles:` and `except:`.
pub const profiles = enumWords(lib.BootProfile, "a boot profile", &.{}, &.{});
/// `device:`: a device kind the root hands init, or `entropy`.
pub const devices = enumWords(lib.DeviceKind, "a kind of device", &.{"none"}, &.{.{ .name = "entropy", .doc = "the right to seed the kernel's random pool" }});

/// `grant:`: authority given at spawn by a flag, not as a capability.
pub const Grant = enum { log, spawner, bootfs, introspect, clock, hypervisor };
pub const grants: Words = .{ .what = "a grant", .words = &.{
    .{ .name = "log", .doc = "the log (given whether or not it is named)" },
    .{ .name = "spawner", .doc = "the right to start domains" },
    .{ .name = "bootfs", .doc = "the boot archive's files" },
    .{ .name = "introspect", .doc = "every domain's name and costs (in a session: an administrator's only)" },
    .{ .name = "clock", .doc = "the right to set the wall clock" },
    .{ .name = "hypervisor", .doc = "the hypervisor, for a VMM (never in a session)" },
} };

/// `display:`: the displays a boot may choose (`display=NAME`; the same
/// list as lib/bootflags.zig's `displays`, which init holds it to).
pub const displays: Words = .{ .what = "a display a boot may choose", .words = &.{
    .{ .name = "firmware", .doc = "the firmware's picture: no display driver" },
    .{ .name = "flip", .doc = "the Pi's display driver" },
} };

pub const nodes: Words = .{ .what = "a node", .words = &.{
    .{ .name = "boot", .doc = "the program's node id is the boot's" },
} };

// ------------------------------------------------------------ the shapes

/// `app:`: the application's entry (shared/apps.zig's metadata keys, in
/// their order; a key it does not know refuses the unit file).
pub const app: Shape = .{ .what = "`app`", .unknown = .refused, .keys = &.{
    .{ .name = "name", .kind = .string, .summary = "the application's name, as the launcher shows it", .required = true, .wrong = .refused },
    .{ .name = "description", .kind = .string, .summary = "one line saying what it does", .required = true, .wrong = .refused },
    .{ .name = "icon", .kind = .string, .summary = "an icon from the toolkit's catalog (lib/ui/icons)", .required = true, .wrong = .refused },
    .{ .name = "window", .kind = .string, .summary = "its window's title, which the dock matches it by", .required = true, .wrong = .refused },
    .{ .name = "dock", .kind = .boolean, .summary = "pinned to the dock", .wrong = .refused },
    .{ .name = "order", .kind = .number, .summary = "where it comes among the applications (0 to 65535)", .wrong = .refused, .range = .{ .min = 0, .max = 65535 } },
} };

pub const budget: Shape = .{ .what = "`budget`", .keys = &.{
    .{ .name = "kobj", .kind = .number, .summary = "bytes of kernel objects it may hold" },
    .{ .name = "user", .kind = .number, .summary = "bytes of memory it may map" },
    .{ .name = "cpu", .kind = .number_or_string, .summary = "its share of one core: permille (500) or a percentage (\"50%\")", .format = .percent },
} };

pub const restart: Shape = .{ .what = "`restart`", .keys = &.{
    .{ .name = "max", .kind = .number, .summary = "how many deaths in a row it is started again after" },
    .{ .name = "period", .kind = .number, .summary = "seconds: a life that long earns the budget back" },
} };

pub const certify: Shape = .{ .what = "`certify`", .keys = &.{
    .{ .name = "root", .kind = .string, .summary = "the fabric root's seed, by its path in the archive", .required = true, .wrong = .refused },
    .{ .name = "node", .kind = .number, .summary = "this node's id (the boot's, under `node: boot`)" },
    .{ .name = "gossip", .kind = .boolean, .summary = "the certificate may gossip" },
    .{ .name = "spawn", .kind = .boolean, .summary = "the certificate may spawn on other nodes" },
    .{ .name = "state", .kind = .string, .summary = "where the fabric's state is kept (state/fabric)" },
    .{ .name = "seeds", .kind = .numbers, .summary = "the nodes it starts from (at most 4)" },
} };

/// What a give names to be given: the first of these it has is read
/// (in this order), and the others are not.
pub const give_sources = [_][]const u8{ "secret", "file", "unit", "boot", "root", "device", "shm", "fs", "netview", "self", "session" };
/// The sources that need a `tag:` (all but a secret and a file).
const tag_sources: []const []const u8 = give_sources[2..];

pub const give: Shape = .{
    .what = "a give",
    .keys = &.{
        // What is given.
        .{ .name = "tag", .kind = .string, .summary = "the capability's tag, which the program asks for it by", .words = &tags, .wrong = .dropped },
        .{ .name = "secret", .kind = .string, .summary = "bytes from the archive, staged in the program's buffer and wiped", .wrong = .dropped },
        .{ .name = "file", .kind = .string, .summary = "a file from the archive, delivered as bytes (with a tag: as a buffer)", .wrong = .dropped },
        .{ .name = "unit", .kind = .string, .summary = "a channel to that unit (started if it is not up)", .wrong = .dropped },
        .{ .name = "boot", .kind = .string, .summary = "the firmware's boot partition on the system's disk", .wrong = .dropped },
        .{ .name = "root", .kind = .string, .summary = "the partition the boot named as the system's", .wrong = .dropped },
        .{ .name = "device", .kind = .string, .summary = "a device of this kind, from the root", .words = &devices, .wrong = .fails },
        .{ .name = "shm", .kind = .number, .summary = "a fresh shared buffer of this many pages" },
        .{ .name = "fs", .kind = .string, .summary = "a view of this folder of the filesystem", .wrong = .dropped },
        .{ .name = "netview", .kind = .string, .summary = "a view of the network service", .wrong = .dropped },
        .{ .name = "self", .kind = .present, .summary = "an end of this init's own channel" },
        .{ .name = "session", .kind = .boolean_or_string, .summary = "the session's capability of this tag (or of the tag named)", .words = &tags, .wrong = .fails },
        // Beside a unit.
        .{ .name = "pin", .kind = .number, .summary = "one pin of that pin driver", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "part", .kind = .number, .summary = "one partition of the disk that partition service reads", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "reset", .kind = .number, .summary = "one line of that reset driver", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "class", .kind = .number, .summary = "one USB class on that host controller's driver (3: keyboards and mice)", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "protocol", .kind = .number, .summary = "beside `class`: only this protocol of it", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "clock", .kind = .number, .summary = "one clock of that clock driver", .wrong = .dropped, .beside = &.{"unit"} },
        .{ .name = "control", .kind = .boolean, .summary = "the unit's control end, not a client's", .beside = tag_sources },
        .{ .name = "prefs", .kind = .boolean, .summary = "a named unit's preferences end", .beside = tag_sources },
        .{ .name = "alarms", .kind = .boolean, .summary = "a poster's end that may set alarms", .beside = tag_sources },
        // Beside a view.
        .{ .name = "ro", .kind = .boolean, .summary = "a view that cannot write", .beside = &.{ "fs", "session" } },
        .{ .name = "mkdir", .kind = .boolean, .summary = "make the folder first", .beside = &.{"fs"} },
        .{ .name = "names", .kind = .boolean, .summary = "a view that lists its folder and does nothing else", .beside = &.{ "fs", "session" } },
        // Beside a network view.
        .{ .name = "allow", .kind = .string, .summary = "the one IPv4 address it may reach", .wrong = .dropped, .format = .ipv4, .beside = &.{"netview"} },
        .{ .name = "port", .kind = .number, .summary = "the one port it may reach", .beside = &.{"netview"} },
        // Any capability.
        .{ .name = "index", .kind = .number, .summary = "which of several: the i-th device, or the slot it is filed under", .beside = tag_sources },
        .{ .name = "unlock", .kind = .string, .summary = "beside `root`: the key service that opens the volume", .wrong = .dropped, .beside = tag_sources },
        // When it is made: every give.
        .{ .name = "optional", .kind = .boolean, .summary = "a give that cannot be made is skipped, not fatal" },
        .{ .name = "unattended", .kind = .boolean, .summary = "made only on a boot that says `unattended` (true) or not (false)" },
        .{ .name = "profiles", .kind = .strings, .summary = "made only under these boot profiles", .words = &profiles },
        .{ .name = "except", .kind = .strings, .summary = "not made under these boot profiles", .words = &profiles },
        .{ .name = "late", .kind = .boolean, .summary = "made once the system is up, not when the unit starts" },
    },
};

/// The unit file itself. In the order init reads its keys.
pub const unit: Shape = .{ .what = "a unit file", .keys = &.{
    .{ .name = "image", .kind = .string, .summary = "the program: an image in the boot archive", .words = &images, .required = true, .wrong = .refused },
    .{ .name = "app", .kind = .record, .summary = "its entry in the launcher and the dock", .fields = &app, .wrong = .refused },
    .{ .name = "arg", .kind = .number, .summary = "a number the program is handed at its start" },
    .{ .name = "node", .kind = .string, .summary = "`boot`: its node id is the boot's (arg becomes role | node << 8)", .words = &nodes },
    .{ .name = "cores", .kind = .numbers, .summary = "the cores it may run on (0 to 63)", .range = .{ .min = 0, .max = 63 } },
    .{ .name = "budget", .kind = .record, .summary = "what it may use: kernel objects, memory and CPU", .fields = &budget },
    .{ .name = "grant", .kind = .strings, .summary = "authority given at spawn by flag: log, clock ...", .words = &grants },
    .{ .name = "give", .kind = .records, .summary = "the capabilities it is handed at its start", .fields = &give },
    .{ .name = "restart", .kind = .record, .summary = "how often it is started again after it dies", .fields = &restart },
    .{ .name = "instead", .kind = .string, .summary = "the unit started in its place once it is out of restarts" },
    .{ .name = "profiles", .kind = .strings, .summary = "the boot profiles under which it starts at boot", .words = &profiles },
    .{ .name = "essential", .kind = .boolean, .summary = "its death takes the system (or the session) down" },
    .{ .name = "oneshot", .kind = .boolean, .summary = "a step: it runs to its end, and exit 0 starts what follows it" },
    .{ .name = "after", .kind = .string, .summary = "the step that must finish before it starts" },
    .{ .name = "trial", .kind = .string, .summary = "started only at a boot that says try=NAME for itself alone" },
    .{ .name = "not_with", .kind = .string_or_strings, .summary = "units never up at the same time as this one" },
    .{ .name = "display", .kind = .string, .summary = "this unit is that display: started when the boot chooses it or none", .words = &displays, .wrong = .unchosen },
    .{ .name = "guard", .kind = .string, .summary = "a file it writes before what could leave the machine unusable" },
    .{ .name = "guard_note", .kind = .string, .summary = "what the machine does without it, for the notice" },
    .{ .name = "script", .kind = .string, .summary = "the script mshrun runs, by its path in the unit's view" },
    .{ .name = "words", .kind = .strings, .summary = "words for the script (its $args), after its path" },
    .{ .name = "install", .kind = .boolean, .summary = "it fills the store with the archive's programs" },
    .{ .name = "partitions", .kind = .boolean, .summary = "a partition service, asked for the system's partition" },
    .{ .name = "early", .kind = .boolean, .summary = "started before the profile's other units" },
    .{ .name = "once", .kind = .boolean, .summary = "started at a boot whose arguments were for that boot only" },
    .{ .name = "named", .kind = .boolean, .summary = "the service is told who each client is" },
    .{ .name = "drill", .kind = .number_or_boolean, .summary = "a session unit only of that drill set (1 to 7; true is 1)" },
    .{ .name = "certify", .kind = .record, .summary = "the fabric certificate it is issued", .fields = &certify },
    .{ .name = "run", .kind = .boolean, .summary = "the shell may run it by this unit's name (a manifest in the store)" },
} };

/// The booleans, as words to complete.
pub const booleans: Words = .{ .what = "a boolean", .words = &.{ .{ .name = "true", .doc = "yes" }, .{ .name = "false", .doc = "no" } } };

// ----------------------------------------------- names init reads them by

fn KeyEnum(comptime s: *const Shape) type {
    comptime var names: [s.keys.len][]const u8 = undefined;
    comptime var vals: [s.keys.len]u8 = undefined;
    inline for (s.keys, 0..) |k, i| {
        names[i] = k.name;
        vals[i] = i;
    }
    const n = names;
    const v = vals;
    return @Enum(u8, .exhaustive, &n, &v);
}

/// The names of each record's keys, as enums made from the table: what
/// init's accessors take (`unitKey(r, .image)`), so it cannot read a key
/// the table does not have.
pub const Unit = KeyEnum(&unit);
pub const Give = KeyEnum(&give);
pub const App = KeyEnum(&app);
pub const Budget = KeyEnum(&budget);
pub const Restart = KeyEnum(&restart);
pub const Certify = KeyEnum(&certify);

comptime {
    // `app`'s keys are the application metadata's, in its order.
    std.debug.assert(app.keys.len == apps.metadata_keys.len);
    for (app.keys, apps.metadata_keys, 0..) |k, m, i| {
        std.debug.assert(std.mem.eql(u8, k.name, m));
        std.debug.assert(k.required == (i < apps.required));
    }
    // `grant:`'s words are the grants init switches on, in order.
    for (std.meta.fieldNames(Grant), grants.words) |g, w| std.debug.assert(std.mem.eql(u8, g, w.name));
    std.debug.assert(grants.words.len == std.meta.fieldNames(Grant).len);
    // Every give source is a give key.
    for (give_sources) |s| std.debug.assert(give.find(s) != null);
}

fn isIdent(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// The first name of `E` that `src` never reads through `accessor` (a
/// call written `accessor(x, .name)`), or null when it reads them all.
/// Init runs it at comptime over its own source, so a key the table
/// gains is a build failure until init reads it.
pub fn unread(comptime E: type, src: []const u8, accessor: []const u8) ?[]const u8 {
    const names = comptime std.meta.fieldNames(E);
    var seen = [_]bool{false} ** names.len;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, accessor)) |at| {
        i = at + accessor.len;
        if (at > 0 and isIdent(src[at - 1])) continue;
        if (i >= src.len or src[i] != '(') continue;
        var j = i + 1;
        while (j < src.len and (isIdent(src[j]) or src[j] == '.')) j += 1;
        if (!std.mem.startsWith(u8, src[j..], ", .")) continue;
        j += 3;
        const start = j;
        while (j < src.len and isIdent(src[j])) j += 1;
        if (j >= src.len or src[j] != ')') continue;
        for (names, 0..) |n, k| {
            if (std.mem.eql(u8, n, src[start..j])) seen[k] = true;
        }
    }
    for (seen, 0..) |s, k| if (!s) return names[k];
    return null;
}

// -------------------------------------------------------------- paths

/// The folders unit files are read from: the boot archive's units, and
/// a session's (the template, the graphical template, and a home's own
/// `conf/units/`, which is the first one's name).
pub const dirs = [_][]const u8{ lib.unit_dir, lib.session_unit_dir, lib.session_gui_unit_dir };

fn hasDir(path: []const u8, dir: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, path, i, dir)) |at| {
        if (at == 0 or path[at - 1] == '/') return true;
        i = at + 1;
    }
    return false;
}

/// Is the file at `path` a unit file, by where it is (a `conf/units/`,
/// `conf/session/` or `conf/sessiongui/` folder anywhere in its path)?
/// What the lint and the Editor both go by; neither guesses from text.
pub fn isUnitPath(path: []const u8) bool {
    for (dirs) |d| if (hasDir(path, d)) return true;
    return false;
}

/// A session's unit file (its init refuses `hypervisor`; it grants
/// `introspect` only in an administrator's session, which the file
/// cannot know).
pub fn isSessionPath(path: []const u8) bool {
    return hasDir(path, lib.session_unit_dir) or hasDir(path, lib.session_gui_unit_dir);
}

/// The unit's name: the file's, less `.msh`.
pub fn nameOf(path: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
    return if (std.mem.endsWith(u8, base, lib.unit_ext)) base[0 .. base.len - lib.unit_ext.len] else base;
}

// --------------------------------------------------------- suggestions

/// The edit distance between two short words (insertions, deletions,
/// substitutions, and two letters swapped), or a large number when
/// either is longer than 32 bytes.
pub fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > 32 or b.len > 32) return 99;
    var rows: [3][33]usize = undefined;
    for (0..b.len + 1) |j| rows[0][j] = j;
    var prev2: usize = 2;
    var prev: usize = 0;
    var cur: usize = 1;
    for (1..a.len + 1) |i| {
        rows[cur][0] = i;
        for (1..b.len + 1) |j| {
            const cost: usize = if (std.ascii.toLower(a[i - 1]) == std.ascii.toLower(b[j - 1])) 0 else 1;
            var d = @min(rows[prev][j] + 1, rows[cur][j - 1] + 1, rows[prev][j - 1] + cost);
            if (i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]) d = @min(d, rows[prev2][j - 2] + 1);
            rows[cur][j] = d;
        }
        prev2 = prev;
        prev = cur;
        cur = (cur + 1) % 3;
    }
    return rows[prev][b.len];
}

/// The nearest of `names` to `word`, when one is near enough to be what
/// was meant: two edits at most, and fewer than half the word.
pub fn nearest(word: []const u8, names: anytype) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = 3;
    for (names) |n| {
        const name: []const u8 = if (@TypeOf(n) == Key or @TypeOf(n) == Word) n.name else n;
        const d = distance(word, name);
        if (d < best_d and d * 2 < @max(word.len, name.len)) {
            best = name;
            best_d = d;
        }
    }
    return best;
}

pub fn wordIn(w: *const Words, name: []const u8) bool {
    for (w.words) |x| if (std.mem.eql(u8, x.name, name)) return true;
    return false;
}

fn isIpv4(s: []const u8) bool {
    var octets: usize = 0;
    var cur: u32 = 0;
    var have = false;
    for (s) |c| {
        if (c == '.') {
            if (!have) return false;
            octets += 1;
            cur = 0;
            have = false;
        } else if (c >= '0' and c <= '9') {
            cur = cur * 10 + (c - '0');
            if (cur > 255) return false;
            have = true;
        } else return false;
    }
    return have and octets == 3;
}

// ------------------------------------------------------------- reading

/// Where a unit file's text is checked from: its path tells a session's
/// unit from the system's, and names the unit (`app:` is checked with
/// the name it will carry).
pub const Options = struct {
    session: bool = false,
    name: []const u8 = "",
};

/// The reading of a unit file's text, for the copy of the interpreter
/// the caller has (`mshl`: lib/mshl.zig as one module or another).
pub fn Reader(comptime mshl: type) type {
    return struct {
        const Value = mshl.Value;
        pub const Problem = mshl.Problem;

        /// Bytes of the text: a value's, or a record key's.
        pub const Span = struct { start: usize, end: usize };

        /// Where each part of a value is in the text: its own bytes, and
        /// for a list or a record each item's (and each key's).
        pub const Node = struct {
            span: Span,
            kids: []Node = &.{},
            keys: []Span = &.{},
        };

        // ---------------------------------------------------- tokens

        pub const Tok = struct {
            start: usize,
            end: usize,
            class: mshl.TokenClass,
            /// A line break came before it, outside a string.
            brk: bool,
        };

        /// Every token of a text but its comments, line by line.
        pub const Tokens = struct {
            src: []const u8,
            next_line: usize = 0,
            line_start: usize = 0,
            lt: mshl.LineTokens = undefined,
            state: mshl.LineState = .code,
            started: bool = false,
            pending_brk: bool = false,
            peeked: ?Tok = null,
            /// Hand back comments too (where the cursor is matters).
            keep_comments: bool = false,

            fn openLine(t: *Tokens) bool {
                if (t.started) t.state = t.lt.endState();
                if (t.next_line > t.src.len) return false;
                t.started = true;
                t.line_start = t.next_line;
                const rest = t.src[t.line_start..];
                const brk = std.mem.indexOfAny(u8, rest, "\r\n");
                const line_end = t.line_start + (brk orelse rest.len);
                t.next_line = if (brk) |b| blk: {
                    const at = t.line_start + b;
                    break :blk if (t.src[at] == '\r' and at + 1 < t.src.len and t.src[at + 1] == '\n') at + 2 else at + 1;
                } else t.src.len + 1;
                t.lt = mshl.LineTokens.init(t.src[t.line_start..line_end], t.state);
                return true;
            }

            pub fn next(t: *Tokens) ?Tok {
                if (t.peeked) |p| {
                    t.peeked = null;
                    return p;
                }
                if (!t.started) {
                    if (!t.openLine()) return null;
                }
                while (true) {
                    if (t.lt.next()) |s| {
                        if (s.class == .comment and !t.keep_comments) continue;
                        const brk = t.pending_brk;
                        t.pending_brk = false;
                        return .{ .start = t.line_start + s.start, .end = t.line_start + s.end, .class = s.class, .brk = brk };
                    }
                    const was_in_string = t.lt.endState().in_string;
                    if (!t.openLine()) return null;
                    if (!was_in_string) t.pending_brk = true;
                }
            }

            pub fn peek(t: *Tokens) ?Tok {
                if (t.peeked == null) t.peeked = t.next();
                return t.peeked;
            }
        };

        fn text(src: []const u8, tok: Tok) []const u8 {
            return src[tok.start..tok.end];
        }

        fn isPunct(src: []const u8, tok: Tok, ch: u8) bool {
            return (tok.class == .punct or tok.class == .operator) and tok.end == tok.start + 1 and src[tok.start] == ch;
        }

        fn isSep(src: []const u8, tok: Tok) bool {
            return isPunct(src, tok, ',') or isPunct(src, tok, ';');
        }

        fn isCloser(src: []const u8, tok: Tok) bool {
            return isPunct(src, tok, '}') or isPunct(src, tok, ']') or isPunct(src, tok, ')');
        }

        // ---------------------------------------------- the span tree

        const Walk = struct {
            a: std.mem.Allocator,
            src: []const u8,
            t: Tokens,

            fn skipSeps(w: *Walk) void {
                while (w.t.peek()) |p| {
                    if (!isSep(w.src, p)) return;
                    _ = w.t.next();
                }
            }

            /// The tokens of `v`, which the text was parsed into: a
            /// mismatch means this reading and the parser's differ, and
            /// the caller does without positions.
            fn node(w: *Walk, v: Value) error{ OutOfMemory, Unmatched }!Node {
                w.skipSeps();
                const first = w.t.next() orelse return error.Unmatched;
                switch (v) {
                    .record => |r| {
                        if (!isPunct(w.src, first, '{')) return error.Unmatched;
                        const kids = try w.a.alloc(Node, r.keys.len);
                        const keys = try w.a.alloc(Span, r.keys.len);
                        for (r.vals, 0..) |fv, i| {
                            w.skipSeps();
                            const k = w.t.next() orelse return error.Unmatched;
                            if (k.class != .key) return error.Unmatched;
                            keys[i] = .{ .start = k.start, .end = k.end -| 1 };
                            kids[i] = try w.node(fv);
                        }
                        w.skipSeps();
                        const close = w.t.next() orelse return error.Unmatched;
                        if (!isPunct(w.src, close, '}')) return error.Unmatched;
                        return .{ .span = .{ .start = first.start, .end = close.end }, .kids = kids, .keys = keys };
                    },
                    .list => |l| {
                        if (!isPunct(w.src, first, '[')) return error.Unmatched;
                        const kids = try w.a.alloc(Node, l.len);
                        for (l, 0..) |item, i| kids[i] = try w.node(item);
                        w.skipSeps();
                        const close = w.t.next() orelse return error.Unmatched;
                        if (!isPunct(w.src, close, ']')) return error.Unmatched;
                        return .{ .span = .{ .start = first.start, .end = close.end }, .kids = kids };
                    },
                    else => {
                        // A scalar: one token, or what reads as one (a
                        // negative number, `(exact "1/3")`, a string over
                        // lines), up to a separator, a closer, a key or
                        // a line's end.
                        if (isPunct(w.src, first, '{') or isPunct(w.src, first, '[') or first.class == .key) {
                            // `{}` is the empty record.
                            if (isPunct(w.src, first, '{')) {
                                const close = w.t.next() orelse return error.Unmatched;
                                if (!isPunct(w.src, close, '}')) return error.Unmatched;
                                return .{ .span = .{ .start = first.start, .end = close.end } };
                            }
                            return error.Unmatched;
                        }
                        var end = first.end;
                        var depth: usize = if (isPunct(w.src, first, '(')) 1 else 0;
                        while (w.t.peek()) |p| {
                            if (depth == 0 and (p.brk or isSep(w.src, p) or isCloser(w.src, p) or p.class == .key)) break;
                            if (isPunct(w.src, p, '(')) depth += 1;
                            if (isPunct(w.src, p, ')')) depth -|= 1;
                            end = p.end;
                            _ = w.t.next();
                        }
                        return .{ .span = .{ .start = first.start, .end = end } };
                    },
                }
            }
        };

        /// The span tree of `v`, read from `src` (which parsed to it),
        /// or null when the token walk does not match the value.
        pub fn spans(a: std.mem.Allocator, src: []const u8, v: Value) error{OutOfMemory}!?Node {
            var w: Walk = .{ .a = a, .src = src, .t = .{ .src = src } };
            return w.node(v) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unmatched => null,
            };
        }

        // ------------------------------------------------- the check

        const Checker = struct {
            a: std.mem.Allocator,
            src: []const u8,
            opts: Options,
            out: std.ArrayList(Problem) = .empty,
            /// Positions are known (the span tree matched).
            placed: bool,

            fn at(c: *Checker, s: Span) Span {
                return if (c.placed) s else .{ .start = 0, .end = 0 };
            }

            fn say(c: *Checker, s: Span, e: Effect, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
                if (c.out.items.len >= mshl.max_problems) return;
                const msg = try std.fmt.allocPrint(c.a, fmt, args);
                const p = c.at(s);
                try c.out.append(c.a, .{ .start = p.start, .end = p.end, .severity = if (e.isError()) .err else .warn, .msg = msg });
            }

            fn fits(k: Kind, v: Value) bool {
                return switch (k) {
                    .string => v == .str,
                    .number => v == .int,
                    .boolean => v == .bool,
                    .record => v == .record,
                    .strings, .numbers, .records => v == .list,
                    .string_or_strings => v == .str or v == .list,
                    .number_or_boolean => v == .int or v == .bool,
                    .number_or_string => v == .int or v == .str,
                    .boolean_or_string => v == .bool or v == .str,
                    .present => true,
                };
            }

            fn record(c: *Checker, shape: *const Shape, r: mshl.Record, n: ?Node) error{OutOfMemory}!void {
                const whole: Span = if (n) |x| x.span else .{ .start = 0, .end = 0 };
                for (r.keys, r.vals, 0..) |name, v, i| {
                    const kn: ?Node = if (n) |x| (if (i < x.kids.len) x.kids[i] else null) else null;
                    const ks: Span = if (n) |x| (if (i < x.keys.len) x.keys[i] else whole) else whole;
                    // A key given twice: init reads the first.
                    var dup = false;
                    for (r.keys[0..i]) |earlier| dup = dup or std.mem.eql(u8, earlier, name);
                    if (dup) continue;
                    const key = shape.find(name) orelse {
                        if (nearest(name, shape.keys)) |near| {
                            try c.say(ks, shape.unknown, "`{s}` is not a key of {s} ({s}); did you mean `{s}`?", .{ name, shape.what, shape.unknown.says(), near });
                        } else try c.say(ks, shape.unknown, "`{s}` is not a key of {s} ({s})", .{ name, shape.what, shape.unknown.says() });
                        continue;
                    };
                    try c.value(key, v, kn orelse Node{ .span = ks });
                }
                for (shape.keys) |*k| {
                    if (k.required and r.get(k.name) == null) try c.say(.{ .start = whole.start, .end = @min(whole.start + 1, whole.end) }, k.wrong, "{s} needs `{s}` ({s} without it)", .{ shape.what, k.name, k.wrong.says() });
                }
            }

            fn value(c: *Checker, key: *const Key, v: Value, n: Node) error{OutOfMemory}!void {
                if (!fits(key.kind, v)) return c.say(n.span, key.wrong, "`{s}` takes {s}; {s}", .{ key.name, key.kind.says(), key.wrong.says() });
                switch (v) {
                    .list => |l| {
                        const item_kind = key.kind.item();
                        for (l, 0..) |item, i| {
                            const in: Node = if (i < n.kids.len) n.kids[i] else .{ .span = n.span };
                            if (!fits(item_kind, item)) {
                                try c.say(in.span, key.wrong, "each of `{s}` is {s}; {s}", .{ key.name, item_kind.says(), key.wrong.says() });
                                continue;
                            }
                            try c.scalar(key, item, in);
                            if (item == .record) if (key.fields) |f| {
                                if (f == &give) try c.giveRecord(item.record, in) else try c.record(f, item.record, in);
                            };
                        }
                    },
                    .record => |r| if (key.fields) |f| try c.record(f, r, n),
                    else => try c.scalar(key, v, n),
                }
            }

            fn scalar(c: *Checker, key: *const Key, v: Value, n: Node) error{OutOfMemory}!void {
                switch (v) {
                    .str => |s| {
                        if (key.words) |w| if (!wordIn(w, s)) {
                            if (nearest(s, w.words)) |near| {
                                try c.say(n.span, key.wrong, "`{s}` is not {s} ({s}); did you mean `{s}`?", .{ s, w.what, key.wrong.says(), near });
                            } else try c.say(n.span, key.wrong, "`{s}` is not {s} ({s})", .{ s, w.what, key.wrong.says() });
                            return;
                        };
                        switch (key.format) {
                            .any => {},
                            .ipv4 => if (!isIpv4(s)) try c.say(n.span, key.wrong, "`{s}` takes an IPv4 address (10.0.2.2); {s}", .{ key.name, key.wrong.says() }),
                            .percent => if (s.len < 2 or s[s.len - 1] != '%' or std.mem.indexOfNone(u8, s[0 .. s.len - 1], "0123456789") != null)
                                try c.say(n.span, key.wrong, "`{s}` as a string is a percentage (\"50%\"); {s}", .{ key.name, key.wrong.says() }),
                        }
                    },
                    .int => |i| if (key.range) |r| if (i < r.min or i > r.max)
                        try c.say(n.span, key.wrong, "`{s}` is {d} to {d}; {s}", .{ key.name, r.min, r.max, key.wrong.says() }),
                    else => {},
                }
            }

            /// A give: its keys, then what init makes of them together.
            fn giveRecord(c: *Checker, r: mshl.Record, n: Node) error{OutOfMemory}!void {
                try c.record(&give, r, n);
                const head: Span = .{ .start = n.span.start, .end = @min(n.span.start + 1, n.span.end) };
                // The source: the first of `give_sources` it has.
                var source: ?[]const u8 = null;
                for (give_sources) |s| if (r.get(s) != null) {
                    source = s;
                    break;
                };
                const tagless = source == null or !(std.mem.eql(u8, source.?, "secret") or std.mem.eql(u8, source.?, "file"));
                if (tagless and r.get("tag") == null) return c.say(head, .dropped, "a give needs `tag:` (or `secret:`, `file:`); {s}", .{Effect.dropped.says()});
                // `{ tag: store }` alone is not init's: the shell's `run`
                // reads it from the program's manifest (a copy of these
                // gives) as asking for the system store (mshrun's).
                if (source == null) if (r.get("tag")) |t| if (t == .str and std.mem.eql(u8, t.str, "store") and r.keys.len == 1) return;
                const src = source orelse return c.say(head, .dropped, "a give needs what it gives: `unit:`, `fs:`, `session:` ...; {s}", .{Effect.dropped.says()});
                for (r.keys, 0..) |name, i| {
                    const ks: Span = if (i < n.keys.len) n.keys[i] else head;
                    const key = give.find(name) orelse continue;
                    var is_source = false;
                    for (give_sources) |s| is_source = is_source or std.mem.eql(u8, s, name);
                    if (is_source and !std.mem.eql(u8, name, src)) {
                        try c.say(ks, .ignored, "`{s}` is not read: this give's source is `{s}`; {s}", .{ name, src, Effect.ignored.says() });
                        continue;
                    }
                    if (key.beside.len == 0) continue;
                    var ok = false;
                    for (key.beside) |b| ok = ok or std.mem.eql(u8, b, src);
                    if (!ok) try c.say(ks, .ignored, "`{s}` is not read beside `{s}`; {s}", .{ name, src, Effect.ignored.says() });
                }
            }

            /// The combinations init refuses or warns about.
            fn unitRules(c: *Checker, r: mshl.Record, n: Node) error{OutOfMemory}!void {
                const head: Span = .{ .start = n.span.start, .end = @min(n.span.start + 1, n.span.end) };
                if (r.get("words") != null and r.get("script") == null) {
                    const i = indexOf(r, "words").?;
                    try c.say(if (i < n.keys.len) n.keys[i] else head, .ignored, "`words` are read only beside `script`; {s}", .{Effect.ignored.says()});
                }
                if (r.get("give")) |g| if (g == .list and g.list.len > max_gives) {
                    const i = indexOf(r, "give").?;
                    try c.say(if (i < n.keys.len) n.keys[i] else head, .refused, "at most {d} gives; {s}", .{ max_gives, Effect.refused.says() });
                };
                if (r.get("app")) |a| if (a == .record and c.opts.name.len > 0) {
                    const ar = a.record;
                    const text_ok = struct {
                        fn s(v: ?Value) []const u8 {
                            const x = v orelse return "";
                            return if (x == .str) x.str else "";
                        }
                    }.s;
                    const name = text_ok(ar.get("name"));
                    const desc = text_ok(ar.get("description"));
                    const icon = text_ok(ar.get("icon"));
                    const window = text_ok(ar.get("window"));
                    const order: i64 = if (ar.get("order")) |o| (if (o == .int) o.int else 0) else 1000;
                    if (name.len > 0 and desc.len > 0 and icon.len > 0 and window.len > 0 and order >= 0 and order <= 65535) {
                        if (apps.Record.init(c.opts.name, name, desc, icon, window, false, @intCast(order)) == null) {
                            const i = indexOf(r, "app").?;
                            try c.say(if (i < n.keys.len) n.keys[i] else head, .refused, "`app` does not fit: a unit name of 16 letters at most, a name of 48 bytes, a line of 128, a window title of 16; {s}", .{Effect.refused.says()});
                        }
                    }
                };
                // A shell in a session holds the home as its whole
                // filesystem, so the home's img/ is its only store unless
                // it is handed the system's: without `{ tag: store,
                // session: true }` it cannot `run` a program, `use` a
                // module or `install` one (the Terminal, 2026-12-10). A
                // system shell holds the volume, whose img/ is the store.
                if (c.opts.session) if (r.get("image")) |img| if (img == .str and std.mem.eql(u8, img.str, "shell")) {
                    var has_store = false;
                    if (r.get("give")) |g| if (g == .list) for (g.list) |item| {
                        if (item != .record) continue;
                        const t = item.record.get("tag") orelse continue;
                        if (t == .str and std.mem.eql(u8, t.str, "store")) has_store = true;
                    };
                    if (!has_store) {
                        const i = indexOf(r, "image").?;
                        const s: Span = if (i < n.kids.len) n.kids[i].span else head;
                        if (c.out.items.len < mshl.max_problems) try c.out.append(c.a, .{ .start = c.at(s).start, .end = c.at(s).end, .severity = .warn, .msg = "a session's shell without the system store cannot run programs: give it `{ tag: store, session: true }`" });
                    }
                };
                if (c.opts.session) if (r.get("grant")) |g| if (g == .list) {
                    const gi = indexOf(r, "grant").?;
                    const gn: ?Node = if (gi < n.kids.len) n.kids[gi] else null;
                    for (g.list, 0..) |item, i| {
                        if (item != .str) continue;
                        const s: Span = if (gn) |x| (if (i < x.kids.len) x.kids[i].span else x.span) else head;
                        if (std.mem.eql(u8, item.str, "hypervisor")) try c.say(s, .ignored, "a session's init refuses the `hypervisor` grant", .{});
                        // `introspect` is honoured in an administrator's
                        // session: which one this is is the session
                        // manager's to know, not the file's (Activity asks
                        // for it in every session).
                    }
                };
            }
        };

        fn indexOf(r: mshl.Record, name: []const u8) ?usize {
            for (r.keys, 0..) |k, i| if (std.mem.eql(u8, k, name)) return i;
            return null;
        }

        var parse_ctx: u8 = 0;
        fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const Value, _: ?Value) mshl.Error!?Value {
            return null;
        }

        /// What is wrong with `src` as a unit file: a key init does not
        /// read (with the nearest it does, when one is close), a value of
        /// the wrong kind or outside its set, and what init refuses or
        /// leaves out of the combinations. A text that is not one data
        /// value is one problem (its parse errors are `mshl.check`'s).
        /// Everything is made in `a`, an arena the caller resets.
        pub fn check(a: std.mem.Allocator, src: []const u8, opts: Options) error{OutOfMemory}![]const Problem {
            var it = mshl.Interp.init(a, a, .{ .ctx = &parse_ctx, .call = noHost });
            var c: Checker = .{ .a = a, .src = src, .opts = opts, .placed = false };
            const v = it.parseData(src) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try c.say(.{ .start = 0, .end = 0 }, .refused, "not a unit file: {s}", .{if (it.err_msg.len > 0) it.err_msg else "one data value expected"});
                    return c.out.items;
                },
            };
            if (v != .record) {
                try c.say(.{ .start = 0, .end = 0 }, .refused, "a unit file is one record `{{ ... }}`; {s}", .{Effect.refused.says()});
                return c.out.items;
            }
            const tree = try spans(a, src, v);
            c.placed = tree != null;
            const top: Node = tree orelse .{ .span = .{ .start = 0, .end = 0 } };
            try c.record(&unit, v.record, if (tree != null) top else null);
            try c.unitRules(v.record, top);
            std.mem.sort(Problem, c.out.items, {}, struct {
                fn before(_: void, x: Problem, y: Problem) bool {
                    return x.start < y.start;
                }
            }.before);
            return c.out.items;
        }

        // -------------------------------------------- where the cursor is

        pub const Place = struct {
            what: enum { none, key, value } = .none,
            /// `key`: the record whose keys go there; `value`: the key
            /// whose value (or list item) goes there.
            shape: ?*const Shape = null,
            key: ?*const Key = null,
            /// The word at the cursor: its bytes, and the part before the
            /// cursor (what a list is matched against).
            start: usize = 0,
            end: usize = 0,
            /// The keys the record already has (not offered again).
            present: [48][]const u8 = undefined,
            npresent: usize = 0,
        };

        const Frame = struct {
            list: bool,
            shape: ?*const Shape = null,
            /// A list's: the key whose value it is.
            key: ?*const Key = null,
            /// A record's: the key whose value comes next.
            pending: ?*const Key = null,
            /// A record's: a key was read and its value has not started.
            after_key: bool = false,
            present: [48][]const u8 = undefined,
            npresent: usize = 0,
        };

        fn isWordByte(ch: u8) bool {
            return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-';
        }

        /// What goes at `cursor` in a unit file's text: a key of the
        /// record it is in (`give`'s inside a give), or a word of the key
        /// it is the value of. From the lexer's tokens up to the cursor,
        /// so a line being typed, which does not parse yet, still has
        /// its place.
        pub fn placeAt(src: []const u8, cursor_in: usize) Place {
            const cursor = @min(cursor_in, src.len);
            var start = cursor;
            while (start > 0 and isWordByte(src[start - 1])) start -= 1;
            var end = cursor;
            while (end < src.len and isWordByte(src[end])) end += 1;
            var stack: [16]Frame = undefined;
            var depth: usize = 0;
            var t: Tokens = .{ .src = src, .keep_comments = true };
            var in_string = false;
            var last_end: usize = 0;
            while (t.next()) |tok| {
                if (tok.start >= start) break;
                if (tok.end > start) {
                    // The cursor is inside a token that began before the
                    // word: a string or a comment.
                    in_string = tok.class == .string or tok.class == .interp or tok.class == .comment;
                    break;
                }
                last_end = tok.end;
                if (tok.class == .comment) continue;
                const top: ?*Frame = if (depth > 0) &stack[depth - 1] else null;
                if (top) |f| if (!f.list and tok.brk) {
                    f.pending = null;
                    f.after_key = false;
                };
                if (isPunct(src, tok, '{') or isPunct(src, tok, '[')) {
                    if (depth == stack.len) return .{};
                    const list = src[tok.start] == '[';
                    var nf: Frame = .{ .list = list };
                    if (top) |f| {
                        const k: ?*const Key = if (f.list) f.key else f.pending;
                        if (list) {
                            nf.key = k;
                        } else if (k) |key| {
                            if (key.kind == .record or key.kind == .records) nf.shape = key.fields;
                        }
                        if (!f.list) {
                            f.pending = null;
                            f.after_key = false;
                        }
                    } else if (!list) nf.shape = &unit;
                    stack[depth] = nf;
                    depth += 1;
                    continue;
                }
                if (isPunct(src, tok, '}') or isPunct(src, tok, ']')) {
                    depth -|= 1;
                    continue;
                }
                const f = top orelse continue;
                if (isSep(src, tok)) {
                    if (!f.list) {
                        f.pending = null;
                        f.after_key = false;
                    }
                    continue;
                }
                if (f.list) continue;
                if (tok.class == .key) {
                    const name = src[tok.start..tok.end -| 1];
                    f.pending = if (f.shape) |s| s.find(name) else null;
                    f.after_key = true;
                    if (f.npresent < f.present.len) {
                        f.present[f.npresent] = name;
                        f.npresent += 1;
                    }
                    continue;
                }
                // A value's token: the key's value has begun.
                if (f.after_key) f.after_key = false else f.pending = null;
            }
            if (in_string or depth == 0) return .{};
            // A line ended since the last token: a record's next entry.
            if (!stack[depth - 1].list and std.mem.indexOfAny(u8, src[last_end..start], "\r\n") != null) {
                stack[depth - 1].pending = null;
                stack[depth - 1].after_key = false;
            }
            // A word glued to something that is not a separator (`a.b`,
            // `"x`) is no place to complete.
            if (start > 0) {
                const before = src[start - 1];
                if (!(std.ascii.isWhitespace(before) or before == '{' or before == '[' or before == ',' or before == ';' or before == ':')) return .{};
            }
            const f = &stack[depth - 1];
            var place: Place = .{ .start = start, .end = end };
            if (f.list) {
                const key = f.key orelse return .{};
                if (key.words == null) return .{};
                place.what = .value;
                place.key = key;
                return place;
            }
            if (f.after_key) {
                const key = f.pending orelse return .{};
                place.what = .value;
                place.key = key;
                return place;
            }
            // A key's place: nothing of this entry typed before the word
            // on its line but separators.
            const shape = f.shape orelse return .{};
            if (f.pending != null) return .{};
            place.what = .key;
            place.shape = shape;
            place.npresent = f.npresent;
            @memcpy(place.present[0..f.npresent], f.present[0..f.npresent]);
            return place;
        }
    };
}
