//! A line editor for the console byte pipe: cursor movement, history,
//! the Emacs editing keys (with one kill buffer), and tab completion
//! through a host callback. Terminal-agnostic beyond the basics every
//! terminal speaks (CR, backspace, CSI arrows/home/end/delete,
//! clear-to-EOL, and Alt as Esc before the key).
//!
//! The keys (docs/msh-shell.md lists them for users):
//!   Ctrl-A / Home, Ctrl-E / End      start, end of the line
//!   Ctrl-B / Left, Ctrl-F / Right    a character
//!   Alt-B / Ctrl-Left / Alt-Left     a word back
//!   Alt-F / Ctrl-Right / Alt-Right   a word on
//!   Backspace, Ctrl-D / Delete       the character before, under the cursor
//!   Ctrl-W / Alt-Backspace           cut the word before the cursor
//!   Alt-D                            cut the word after it
//!   Ctrl-U, Ctrl-K                   cut to the start, to the end
//!   Ctrl-Y                           put back what was cut last
//!   Up / Ctrl-P, Down / Ctrl-N       history; Ctrl-R searches it
//!   Ctrl-L                           clear the screen; Tab completes
//!   Ctrl-C                           abandon the line
//! Words are runs of anything but a space, as in the desktop's fields.
//! Output is written once for each batch of keys read (`put`/`flush`).
//!
//! The line is UTF-8, and every key that moves or deletes takes a whole
//! extended grapheme cluster (UAX #29, `lib/grapheme.zig`): a letter and
//! its accents, a Hangul syllable, an emoji sequence, a flag. Backspace
//! deletes the cluster before the cursor whole, as fish and reedline do
//! (readline and zsh take one code point, which leaves a bare base
//! after a combining accent is "deleted" from the screen's point of
//! view). The cursor's column is the clusters' cells — 2 for a wide
//! character or an emoji, 1 otherwise — the same arithmetic the
//! Terminal draws with, and what a terminal emulator on a serial line
//! does under UAX #11, so the redraw's `CSI n D` lands where the cursor
//! is. Bytes arriving from the terminal are decoded as a stream: a
//! character split across reads is whole when it lands, and a byte that
//! is not UTF-8 becomes U+FFFD, never a broken line.
//!
//! History is text: the lines, oldest first, each ended by a newline,
//! in a fixed buffer whose oldest lines make room for new ones. That
//! is also what a host keeps between sessions: `history()` after a
//! line is read (`takeChanged`), `loadHistory` before the first. This
//! file touches no filesystem; where the text lives is the host's.
//! A line that begins with a space is not remembered, nor one that
//! begins with a word the host names (`unkept`: a command whose
//! arguments are secrets).
//!
//! Ctrl-R searches it as fzf does: every word typed must be found in a
//! line, its letters in order (case ignored); lines that hold the
//! words whole come first, then the newest. Up/Down (or Ctrl-R again)
//! choose, Enter takes the line into the editor to be run or changed,
//! Ctrl-G or Ctrl-C leaves. The matches are listed under the prompt
//! when the terminal answers a cursor-position question (asked each
//! time a search starts; a real terminal answers, and the answer is
//! its width); one that does not gets the chosen match on the prompt's
//! own line, which needs nothing but CR and clear-to-EOL.

pub const max_line = 512;
pub const history_bytes = 16 * 1024;
pub const max_query = 64;
pub const max_shown = 8;
pub const max_candidates = 32;
pub const candidate_len = 64;

pub const Io = struct {
    ctx: *anyopaque,
    /// Blocking read of at least one byte into buf; returns count.
    read: *const fn (ctx: *anyopaque, buf: []u8) usize,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// Fill `out` with completions of `word` (first = command position);
    /// returns the count. A candidate ending in '/' is a directory.
    /// `before` is the line before the word (what completion reads the
    /// word's place from: after `run`, a program).
    complete: *const fn (ctx: *anyopaque, before: []const u8, word: []const u8, first: bool, out: *[max_candidates][candidate_len]u8, lens: *[max_candidates]usize) usize,
};

pub const Editor = struct {
    io: Io,
    /// The UTF-8 decoder over the keys read (a character may arrive in
    /// pieces).
    dec: grapheme.Stream = .{},
    prompt: []const u8,
    buf: [max_line]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,
    /// Lines whose first word is one of these are not remembered.
    unkept: []const []const u8 = &.{},
    hist: [history_bytes]u8 = undefined,
    hist_len: usize = 0,
    hist_changed: bool = false,
    /// Browsing position: where a line starts in `hist`; hist_len =
    /// editing the live line.
    hist_pos: usize = 0,
    saved: [max_line]u8 = undefined,
    saved_len: usize = 0,
    esc: enum { none, esc, csi } = .none,
    csi_arg: usize = 0,
    csi_first: usize = 0,
    searching: bool = false,
    query: [max_query]u8 = undefined,
    query_len: usize = 0,
    /// Which match is chosen (0: the best), and where each shown one
    /// starts in `hist`.
    sel: usize = 0,
    shown: [max_shown]usize = undefined,
    n_shown: usize = 0,
    /// The terminal's width, once it has answered; 0: it has not, and
    /// nothing is drawn below the prompt's line.
    cols: usize = 0,
    /// What was last cut (Ctrl-W, Ctrl-U, Ctrl-K, Alt-D), for Ctrl-Y.
    kill: [max_line]u8 = undefined,
    kill_len: usize = 0,
    /// Output not yet written (see `put`).
    out: [4096]u8 = undefined,
    out_len: usize = 0,

    /// Edit one line. Returns the line (empty on ctrl-c). The prompt is
    /// printed here so redraws can reproduce it.
    pub fn readLine(e: *Editor, out: []u8) usize {
        e.len = 0;
        e.cursor = 0;
        e.hist_pos = e.hist_len;
        e.esc = .none;
        e.searching = false;
        e.put(e.prompt);
        var chunk: [64]u8 = undefined;
        while (true) {
            // What the keys so far drew goes out before waiting for more:
            // one write a batch of keys, not one a piece of a redraw.
            e.flush();
            const n = e.io.read(e.io.ctx, &chunk);
            for (chunk[0..n]) |c| {
                switch (e.key(c)) {
                    .none => {},
                    .done => {
                        e.put("\r\n");
                        e.flush();
                        e.remember();
                        const k = @min(e.len, out.len);
                        @memcpy(out[0..k], e.buf[0..k]);
                        return k;
                    },
                    .cancel => {
                        e.put("^C\r\n");
                        e.flush();
                        return 0;
                    },
                }
            }
        }
    }

    /// Output, held until the keys in hand are handled (`flush`): the
    /// terminal draws once for what one key changed, however many pieces
    /// the change is written in (the search list is dozens).
    fn put(e: *Editor, bytes: []const u8) void {
        if (e.out_len + bytes.len > e.out.len) e.flush();
        if (bytes.len > e.out.len) return e.io.write(e.io.ctx, bytes);
        @memcpy(e.out[e.out_len..][0..bytes.len], bytes);
        e.out_len += bytes.len;
    }

    fn flush(e: *Editor) void {
        if (e.out_len == 0) return;
        e.io.write(e.io.ctx, e.out[0..e.out_len]);
        e.out_len = 0;
    }

    const Outcome = enum { none, done, cancel };

    fn key(e: *Editor, c: u8) Outcome {
        switch (e.esc) {
            .esc => {
                if (c == '[' or c == 'O') {
                    e.esc = .csi;
                    e.csi_arg = 0;
                    e.csi_first = 0;
                    return .none;
                }
                e.esc = .none;
                if (e.searching) {
                    e.searchEnd(false);
                    return .none;
                }
                // Alt chords, as terminals send them (Esc, then the key).
                switch (c) {
                    'b', 'B' => e.moveTo(wordLeft(e.buf[0..e.len], e.cursor)),
                    'f', 'F' => e.moveTo(wordRight(e.buf[0..e.len], e.cursor)),
                    'd', 'D' => e.cut(e.cursor, killRight(e.buf[0..e.len], e.cursor)),
                    0x7f, 0x08 => e.cut(wordLeft(e.buf[0..e.len], e.cursor), e.cursor),
                    else => {},
                }
                return .none;
            },
            .csi => {
                if (c >= '0' and c <= '9') {
                    e.csi_arg = e.csi_arg * 10 + (c - '0');
                    return .none;
                }
                if (c == ';') {
                    e.csi_first = e.csi_arg;
                    e.csi_arg = 0;
                    return .none;
                }
                e.esc = .none;
                if (c == 'R') {
                    // The terminal's answer to where its cursor is,
                    // asked from its right edge: its width.
                    if (e.csi_arg >= 20 and e.cols != e.csi_arg) {
                        e.cols = e.csi_arg;
                        if (e.searching) e.searchDraw();
                    }
                    return .none;
                }
                if (e.searching) {
                    switch (c) {
                        'A' => e.searchMove(false),
                        'B' => e.searchMove(true),
                        else => {},
                    }
                    return .none;
                }
                switch (c) {
                    'A' => e.histMove(true),
                    'B' => e.histMove(false),
                    // `CSI 1;5C` is Ctrl-Right, `CSI 1;3C` Alt-Right: a word.
                    'C' => if (e.csi_arg == 5 or e.csi_arg == 3) {
                        e.moveTo(wordRight(e.buf[0..e.len], e.cursor));
                    } else e.stepRight(),
                    'D' => if (e.csi_arg == 5 or e.csi_arg == 3) {
                        e.moveTo(wordLeft(e.buf[0..e.len], e.cursor));
                    } else e.stepLeft(),
                    'H' => e.home(),
                    'F' => e.end(),
                    '~' => switch (e.csi_arg) {
                        1, 7 => e.home(),
                        4, 8 => e.end(),
                        3 => e.deleteAt(),
                        else => {},
                    },
                    else => {},
                }
                return .none;
            },
            .none => {},
        }
        if (e.searching) {
            switch (c) {
                '\r', '\n', 0x09 => e.searchEnd(true),
                0x03, 0x07 => e.searchEnd(false),
                0x1b => e.esc = .esc,
                0x12, 0x0e => e.searchMove(true),
                0x10 => e.searchMove(false),
                0x7f, 0x08 => if (e.query_len > 0) {
                    // A whole cluster, not a byte of one.
                    e.query_len = grapheme.prevStart(e.query[0..e.query_len], e.query_len);
                    e.searchFind();
                },
                0x15 => {
                    e.query_len = 0;
                    e.searchFind();
                },
                else => if (((c >= 0x20 and c < 0x7f) or c >= 0x80) and e.query_len < max_query) {
                    e.query[e.query_len] = c;
                    e.query_len += 1;
                    e.searchFind();
                },
            }
            return .none;
        }
        switch (c) {
            '\r', '\n' => return .done,
            0x03 => return .cancel,
            0x1b => e.esc = .esc,
            0x12 => e.searchBegin(),
            0x7f, 0x08 => if (e.cursor > 0) {
                e.cursor = e.clusterStart();
                e.deleteAt();
            },
            0x01 => e.home(),
            0x05 => e.end(),
            0x02 => e.stepLeft(),
            0x06 => e.stepRight(),
            0x0b => e.cut(e.cursor, e.len), // ctrl-k: to the end
            0x15 => e.cut(0, e.cursor), // ctrl-u: to the start
            0x17 => e.cut(wordLeft(e.buf[0..e.len], e.cursor), e.cursor), // ctrl-w: the word before
            0x19 => e.yank(), // ctrl-y: what was cut
            // ctrl-d: the character under the cursor; on an empty line,
            // nothing (it does not end the shell: `exit` does).
            0x04 => e.deleteAt(),
            0x10 => e.histMove(true), // ctrl-p
            0x0e => e.histMove(false), // ctrl-n
            0x0c => { // ctrl-l: clear screen
                e.put("\x1b[2J\x1b[H");
                e.redraw();
            },
            0x09 => e.complete(),
            // Printable ASCII; the bytes of a character beyond it are
            // gathered until it is whole.
            else => if (c >= 0x20 and c < 0x7f) {
                e.insert(&.{c});
            } else if (c >= 0x80) {
                var cps: [2]u21 = undefined;
                for (cps[0..e.dec.feed(c, &cps)]) |cp| {
                    var enc: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &enc) catch continue;
                    e.insert(enc[0..n]);
                }
            },
        }
        return .none;
    }

    /// Put `text` (one character's bytes, or ASCII) at the cursor. At the
    /// end of the line it is echoed as it is (a mark joins the cluster
    /// on screen as in the line); inside, the line is redrawn and the
    /// cursor stays after what was typed, at a cluster's edge.
    fn insert(e: *Editor, text: []const u8) void {
        if (e.len + text.len > max_line) return;
        const at_end = e.cursor == e.len;
        std.mem.copyBackwards(u8, e.buf[e.cursor + text.len .. e.len + text.len], e.buf[e.cursor..e.len]);
        @memcpy(e.buf[e.cursor..][0..text.len], text);
        e.len += text.len;
        e.cursor += text.len;
        if (at_end) {
            e.put(text);
        } else {
            e.cursor = grapheme.snapForward(e.buf[0..e.len], e.cursor);
            e.redraw();
        }
    }

    /// Delete the cluster under the cursor.
    fn deleteAt(e: *Editor) void {
        if (e.cursor >= e.len) return;
        const n = grapheme.next(e.buf[0..e.len], e.cursor).len;
        std.mem.copyForwards(u8, e.buf[e.cursor..], e.buf[e.cursor + n .. e.len]);
        e.len -= n;
        e.redraw();
    }

    /// The cluster before the cursor, and the one after it: where Left
    /// and Right go.
    fn clusterStart(e: *const Editor) usize {
        return grapheme.prevStart(e.buf[0..e.len], e.cursor);
    }
    fn clusterEnd(e: *const Editor) usize {
        return e.cursor + grapheme.next(e.buf[0..e.len], e.cursor).len;
    }

    /// Move a cluster left or right, telling the terminal by its cells.
    fn stepLeft(e: *Editor) void {
        if (e.cursor == 0) return;
        const to = e.clusterStart();
        const w = grapheme.width(e.buf[to..e.cursor]);
        e.cursor = to;
        e.moveCells(w, 'D');
    }
    fn stepRight(e: *Editor) void {
        if (e.cursor >= e.len) return;
        const to = e.clusterEnd();
        const w = grapheme.width(e.buf[e.cursor..to]);
        e.cursor = to;
        e.moveCells(w, 'C');
    }
    fn moveCells(e: *Editor, w: usize, final: u8) void {
        if (w == 0) return;
        if (w == 1) return e.put(if (final == 'C') "\x1b[C" else "\x1b[D");
        var seq: [16]u8 = undefined;
        e.put(seq[0..fmtCsi(&seq, w, final)]);
    }

    /// Cut [lo, hi) into the kill buffer and redraw. The ends are taken
    /// to clusters' edges (a word's edge after a space is one, unless a
    /// mark sits on that space).
    fn cut(e: *Editor, lo_at: usize, hi_at: usize) void {
        const lo = grapheme.snapBack(e.buf[0..e.len], lo_at);
        const hi = grapheme.snapForward(e.buf[0..e.len], hi_at);
        if (hi <= lo) return;
        e.kill_len = hi - lo;
        @memcpy(e.kill[0..e.kill_len], e.buf[lo..hi]);
        std.mem.copyForwards(u8, e.buf[lo..], e.buf[hi..e.len]);
        e.len -= hi - lo;
        e.cursor = lo;
        e.redraw();
    }

    fn yank(e: *Editor) void {
        if (e.kill_len == 0 or e.len + e.kill_len > max_line) return;
        std.mem.copyBackwards(u8, e.buf[e.cursor + e.kill_len .. e.len + e.kill_len], e.buf[e.cursor..e.len]);
        @memcpy(e.buf[e.cursor..][0..e.kill_len], e.kill[0..e.kill_len]);
        e.len += e.kill_len;
        e.cursor += e.kill_len;
        e.redraw();
    }

    fn moveTo(e: *Editor, to: usize) void {
        const at = if (to < e.cursor) grapheme.snapBack(e.buf[0..e.len], to) else grapheme.snapForward(e.buf[0..e.len], to);
        if (at == e.cursor) return;
        e.cursor = at;
        e.redraw();
    }

    fn home(e: *Editor) void {
        e.cursor = 0;
        e.redraw();
    }

    fn end(e: *Editor) void {
        e.cursor = e.len;
        e.redraw();
    }

    /// Repaint the prompt + line and put the cursor back.
    fn redraw(e: *Editor) void {
        e.put("\r");
        e.put(e.prompt);
        e.put(e.buf[0..e.len]);
        e.put("\x1b[K");
        // Back from the end by the cells after the cursor.
        const back = grapheme.width(e.buf[e.cursor..e.len]);
        if (back > 0) {
            var seq: [16]u8 = undefined;
            const n = fmtCsi(&seq, back, 'D');
            e.put(seq[0..n]);
        }
    }

    fn fmtCsi(out: *[16]u8, n: usize, final: u8) usize {
        out[0] = 0x1b;
        out[1] = '[';
        var digits: [20]u8 = undefined;
        var d: usize = 0;
        var v = n;
        while (true) {
            digits[d] = '0' + @as(u8, @intCast(v % 10));
            d += 1;
            v /= 10;
            if (v == 0) break;
        }
        var k: usize = 2;
        while (d > 0) : (k += 1) {
            d -= 1;
            out[k] = digits[d];
        }
        out[k] = final;
        return k + 1;
    }

    // ------------------------------------------------------------ history

    /// The history as text, for a host to keep.
    pub fn history(e: *const Editor) []const u8 {
        return e.hist[0..e.hist_len];
    }

    /// Whether the history changed since this was last asked.
    pub fn takeChanged(e: *Editor) bool {
        defer e.hist_changed = false;
        return e.hist_changed;
    }

    /// Start from kept history: its lines, the newest that fit.
    pub fn loadHistory(e: *Editor, text: []const u8) void {
        e.hist_len = 0;
        var at: usize = 0;
        while (at < text.len) {
            var stop = at;
            while (stop < text.len and text[stop] != '\n') stop += 1;
            e.add(text[at..stop]);
            at = stop + 1;
        }
        e.hist_pos = e.hist_len;
        e.hist_changed = false;
    }

    /// The line that starts at `at`.
    fn entry(e: *const Editor, at: usize) []const u8 {
        var stop = at;
        while (stop < e.hist_len and e.hist[stop] != '\n') stop += 1;
        return e.hist[at..stop];
    }

    /// Where the line before the one at `at` starts (`at` may be
    /// hist_len); null at the oldest.
    fn before(e: *const Editor, at: usize) ?usize {
        if (at == 0) return null;
        var s = at - 1; // the newline that ends the one before
        while (s > 0 and e.hist[s - 1] != '\n') s -= 1;
        return s;
    }

    fn add(e: *Editor, line: []const u8) void {
        if (line.len == 0 or line.len > max_line) return;
        for (line) |c| if (c < 0x20 or c == 0x7f) return;
        if (e.before(e.hist_len)) |last| if (eql(e.entry(last), line)) return;
        // The oldest lines make room.
        while (e.hist_len + line.len + 1 > history_bytes) {
            const first = e.entry(0).len + 1;
            for (first..e.hist_len) |i| e.hist[i - first] = e.hist[i];
            e.hist_len -= first;
        }
        @memcpy(e.hist[e.hist_len..][0..line.len], line);
        e.hist[e.hist_len + line.len] = '\n';
        e.hist_len += line.len + 1;
        e.hist_changed = true;
    }

    fn remember(e: *Editor) void {
        const line = e.buf[0..e.len];
        if (line.len == 0 or line[0] == ' ') return;
        var word: usize = 0;
        while (word < line.len and line[word] != ' ') word += 1;
        for (e.unkept) |u| if (eql(u, line[0..word])) return;
        e.add(line);
    }

    fn histMove(e: *Editor, up: bool) void {
        if (up) {
            const prev = e.before(e.hist_pos) orelse return;
            if (e.hist_pos == e.hist_len) {
                @memcpy(e.saved[0..e.len], e.buf[0..e.len]);
                e.saved_len = e.len;
            }
            e.hist_pos = prev;
        } else {
            if (e.hist_pos == e.hist_len) return;
            e.hist_pos += e.entry(e.hist_pos).len + 1;
        }
        if (e.hist_pos == e.hist_len) {
            @memcpy(e.buf[0..e.saved_len], e.saved[0..e.saved_len]);
            e.len = e.saved_len;
        } else {
            const text = e.entry(e.hist_pos);
            @memcpy(e.buf[0..text.len], text);
            e.len = text.len;
        }
        e.cursor = e.len;
        e.redraw();
    }

    // ------------------------------------------------------------- search

    fn searchBegin(e: *Editor) void {
        @memcpy(e.saved[0..e.len], e.buf[0..e.len]);
        e.saved_len = e.len;
        e.searching = true;
        e.query_len = 0;
        // Ask the terminal where its cursor is from its right edge. One
        // that answers (`CSI row ; col R`, read like any key) has a
        // width and can be drawn below the prompt; one that does not
        // never says so, and nothing waits for it.
        e.put("\x1b[999C\x1b[6n");
        e.searchFind();
    }

    fn searchFind(e: *Editor) void {
        e.sel = 0;
        e.n_shown = 0;
        var score: [max_shown]u8 = undefined;
        var at = e.hist_len;
        while (e.before(at)) |s| : (at = s) {
            const text = e.entry(s);
            const sc = matchScore(text, e.query[0..e.query_len]);
            if (sc == 0) continue;
            var dup = false;
            for (e.shown[0..e.n_shown]) |o| {
                if (eql(e.entry(o), text)) dup = true;
            }
            if (dup) continue;
            // After every line that scores as well: those are newer.
            var i = e.n_shown;
            while (i > 0 and score[i - 1] < sc) i -= 1;
            if (i == max_shown) continue;
            const last = @min(e.n_shown, max_shown - 1);
            var k = last;
            while (k > i) : (k -= 1) {
                e.shown[k] = e.shown[k - 1];
                score[k] = score[k - 1];
            }
            e.shown[i] = s;
            score[i] = sc;
            if (e.n_shown < max_shown) e.n_shown += 1;
        }
        e.searchDraw();
    }

    fn searchMove(e: *Editor, down: bool) void {
        if (e.n_shown == 0) return;
        if (down) {
            if (e.sel + 1 < e.n_shown) e.sel += 1;
        } else if (e.sel > 0) e.sel -= 1;
        e.searchDraw();
    }

    /// Leave the search: with the chosen line in the editor, or with
    /// the line as it was.
    fn searchEnd(e: *Editor, take: bool) void {
        e.searching = false;
        if (take and e.n_shown > 0) {
            const text = e.entry(e.shown[e.sel]);
            @memcpy(e.buf[0..text.len], text);
            e.len = text.len;
        } else {
            @memcpy(e.buf[0..e.saved_len], e.saved[0..e.saved_len]);
            e.len = e.saved_len;
        }
        e.cursor = e.len;
        e.hist_pos = e.hist_len;
        e.put("\r");
        if (e.cols != 0) e.put("\x1b[J");
        e.redraw();
    }

    const search_prompt = "search> ";

    fn searchDraw(e: *Editor) void {
        const q = e.query[0..e.query_len];
        e.put("\r");
        e.put(search_prompt);
        e.put(q);
        if (e.cols == 0) {
            // One line: the chosen match after the words.
            if (e.n_shown > 0) {
                e.put("  ->  ");
                e.put(e.entry(e.shown[e.sel]));
            } else if (e.query_len > 0) e.put("  (nothing)");
            e.put("\x1b[K");
            return;
        }
        e.put("\x1b[K");
        // The matches under it, each cut to the width so that none
        // wraps and the way back up is a known number of lines.
        e.put("\r\n\x1b[J");
        var lines: usize = 1;
        if (e.n_shown == 0) {
            e.put("  (nothing)");
        } else for (e.shown[0..e.n_shown], 0..) |s, i| {
            if (i != 0) {
                e.put("\r\n");
                lines += 1;
            }
            e.put(if (i == e.sel) "> " else "  ");
            e.put(grapheme.prefixFitting(e.entry(s), e.cols - 3));
        }
        var seq: [16]u8 = undefined;
        e.put(seq[0..fmtCsi(&seq, lines, 'A')]);
        e.put("\r");
        e.put(seq[0..fmtCsi(&seq, search_prompt.len + grapheme.width(q), 'C')]);
    }

    // --------------------------------------------------------- completion

    fn complete(e: *Editor) void {
        // The word under the cursor and whether it is in command position.
        var start = e.cursor;
        while (start > 0 and e.buf[start - 1] != ' ') start -= 1;
        var first = true;
        var i = start;
        while (i > 0) {
            i -= 1;
            const c = e.buf[i];
            if (c == ' ') continue;
            first = c == '|' or c == '(' or c == ';' or c == '{';
            break;
        }
        var cands: [max_candidates][candidate_len]u8 = undefined;
        var lens: [max_candidates]usize = undefined;
        const n = e.io.complete(e.io.ctx, e.buf[0..start], e.buf[start..e.cursor], first, &cands, &lens);
        if (n == 0) return;
        // Common prefix of every candidate.
        var common = lens[0];
        for (cands[1..n], lens[1..n]) |c, l| {
            var k: usize = 0;
            while (k < common and k < l and c[k] == cands[0][k]) k += 1;
            common = k;
        }
        const word_len = e.cursor - start;
        if (common > word_len) {
            e.replaceWord(start, cands[0][0..common]);
        }
        if (n == 1) {
            const last = cands[0][lens[0] - 1];
            if (last != '/') e.insert(" ");
            return;
        }
        // Ambiguous: show the candidates, then repaint the line.
        e.put("\r\n");
        for (cands[0..n], lens[0..n]) |c, l| {
            e.put(c[0..l]);
            e.put("  ");
        }
        e.put("\r\n");
        e.redraw();
    }

    fn replaceWord(e: *Editor, start: usize, text: []const u8) void {
        const tail_len = e.len - e.cursor;
        if (start + text.len + tail_len > max_line) return;
        var tail: [max_line]u8 = undefined;
        @memcpy(tail[0..tail_len], e.buf[e.cursor..e.len]);
        @memcpy(e.buf[start .. start + text.len], text);
        @memcpy(e.buf[start + text.len .. start + text.len + tail_len], tail[0..tail_len]);
        e.len = start + text.len + tail_len;
        e.cursor = start + text.len;
        e.redraw();
    }
};

// Words are what the desktop's text fields take them to be
// (lib/ui/text.zig): runs of anything but a space.

/// The start of the word before `at` (spaces before it skipped first).
pub fn wordLeft(text: []const u8, at: usize) usize {
    var p = at;
    while (p > 0 and text[p - 1] == ' ') p -= 1;
    while (p > 0 and text[p - 1] != ' ') p -= 1;
    return p;
}

/// The start of the word after the one `at` is in.
pub fn wordRight(text: []const u8, at: usize) usize {
    var p = at;
    while (p < text.len and text[p] != ' ') p += 1;
    while (p < text.len and text[p] == ' ') p += 1;
    return p;
}

/// The end of the next word (spaces before it skipped first): what
/// Alt-D cuts.
pub fn killRight(text: []const u8, at: usize) usize {
    var p = at;
    while (p < text.len and text[p] == ' ') p += 1;
    while (p < text.len and text[p] != ' ') p += 1;
    return p;
}

fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// How well `text` answers `query`: 0, not at all; 1, every word of
/// the query is in it with its letters in order; 2, every word is in
/// it whole. An empty query is answered by everything.
pub fn matchScore(text: []const u8, query: []const u8) u8 {
    var score: u8 = 2;
    var at: usize = 0;
    while (at < query.len) {
        while (at < query.len and query[at] == ' ') at += 1;
        var end = at;
        while (end < query.len and query[end] != ' ') end += 1;
        const word = query[at..end];
        at = end;
        if (word.len == 0) continue;
        if (holds(text, word)) continue;
        var k: usize = 0;
        for (text) |c| {
            if (k < word.len and lower(c) == lower(word[k])) k += 1;
        }
        if (k < word.len) return 0;
        score = 1;
    }
    return score;
}

fn holds(text: []const u8, word: []const u8) bool {
    if (word.len > text.len) return false;
    var i: usize = 0;
    while (i + word.len <= text.len) : (i += 1) {
        var k: usize = 0;
        while (k < word.len and lower(text[i + k]) == lower(word[k])) k += 1;
        if (k == word.len) return true;
    }
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

// ---------------------------------------------------------------- tests

const std = @import("std");
const grapheme = @import("mosslib").grapheme;

/// A terminal for the tests: keys to be read, and what was written.
const Fake = struct {
    keys: []const u8 = "",
    at: usize = 0,
    out: [8192]u8 = undefined,
    n: usize = 0,

    fn read(ctx: *anyopaque, buf: []u8) usize {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        // One key at a time, as a console gives them.
        buf[0] = f.keys[f.at];
        f.at += 1;
        return 1;
    }

    fn write(ctx: *anyopaque, bytes: []const u8) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        const k = @min(bytes.len, f.out.len - f.n);
        @memcpy(f.out[f.n..][0..k], bytes[0..k]);
        f.n += k;
    }

    fn complete(_: *anyopaque, _: []const u8, _: []const u8, _: bool, _: *[max_candidates][candidate_len]u8, _: *[max_candidates]usize) usize {
        return 0;
    }

    fn editor(f: *Fake) Editor {
        return .{ .io = .{ .ctx = f, .read = read, .write = write, .complete = complete }, .prompt = "> " };
    }

    fn line(f: *Fake, e: *Editor, keys: []const u8, buf: *[max_line]u8) []const u8 {
        f.keys = keys;
        f.at = 0;
        f.n = 0;
        return buf[0..e.readLine(buf)];
    }

    fn wrote(f: *const Fake, text: []const u8) bool {
        return std.mem.indexOf(u8, f.out[0..f.n], text) != null;
    }
};

test "history is text: lines kept, the same one twice running kept once, and Up walks it" {
    var f: Fake = .{};
    var e = f.editor();
    var b: [max_line]u8 = undefined;
    _ = f.line(&e, "one\r", &b);
    _ = f.line(&e, "two\r", &b);
    _ = f.line(&e, "two\r", &b);
    try std.testing.expectEqualStrings("one\ntwo\n", e.history());
    try std.testing.expect(e.takeChanged());
    try std.testing.expect(!e.takeChanged());
    try std.testing.expectEqualStrings("one", f.line(&e, "\x1b[A\x1b[A\r", &b));
    // Up past the oldest stays; Down past the newest is the live line.
    try std.testing.expectEqualStrings("live", f.line(&e, "live\x1b[A\x1b[A\x1b[A\x1b[A\x1b[B\x1b[B\x1b[B\x1b[B\r", &b));
}

test "a line that begins with a space, or with an unkept word, is not remembered" {
    var f: Fake = .{};
    var e = f.editor();
    e.unkept = &.{"passwd"};
    var b: [max_line]u8 = undefined;
    _ = f.line(&e, " secret thing\r", &b);
    _ = f.line(&e, "passwd old new\r", &b);
    _ = f.line(&e, "passwdx\r", &b);
    try std.testing.expectEqualStrings("passwdx\n", e.history());
}

test "kept history loads, and a full buffer loses its oldest lines whole" {
    var f: Fake = .{};
    var e = f.editor();
    e.loadHistory("alpha\nbeta\n\nbad\x07line\ngamma");
    try std.testing.expectEqualStrings("alpha\nbeta\ngamma\n", e.history());
    try std.testing.expect(!e.takeChanged());
    var b: [max_line]u8 = undefined;
    try std.testing.expectEqualStrings("gamma", f.line(&e, "\x1b[A\r", &b));

    var big: [history_bytes * 2]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (n + 40 < big.len) : (i += 1) {
        n += (std.fmt.bufPrint(big[n..], "command number {d} with some words\n", .{i}) catch unreachable).len;
    }
    e.loadHistory(big[0..n]);
    const h = e.history();
    try std.testing.expect(h.len <= history_bytes and h.len > history_bytes - 64);
    try std.testing.expect(std.mem.startsWith(u8, h, "command number "));
    try std.testing.expect(h[h.len - 1] == '\n');
    var last: [64]u8 = undefined;
    const want = std.fmt.bufPrint(&last, "command number {d} with some words\n", .{i - 1}) catch unreachable;
    try std.testing.expect(std.mem.endsWith(u8, h, want));
}

test "matching: words whole, letters in order, or not at all" {
    try std.testing.expectEqual(@as(u8, 2), matchScore("fetch http://host/kernel8.img", ""));
    try std.testing.expectEqual(@as(u8, 2), matchScore("fetch http://host/kernel8.img", "kernel fetch"));
    try std.testing.expectEqual(@as(u8, 2), matchScore("Power Restart", "restart"));
    try std.testing.expectEqual(@as(u8, 1), matchScore("fetch http://host/kernel8.img", "ftch"));
    try std.testing.expectEqual(@as(u8, 1), matchScore("boot-flags-set quiet", "bfs quiet"));
    try std.testing.expectEqual(@as(u8, 0), matchScore("update", "fetch"));
    try std.testing.expectEqual(@as(u8, 0), matchScore("update", "etadpu"));
}

test "ctrl-r on a terminal that answers nothing: the match on the prompt's line" {
    var f: Fake = .{};
    var e = f.editor();
    e.loadHistory("update\nfetch http://a/kernel8.img\npower restart\nfetch http://b/other\n");
    var b: [max_line]u8 = undefined;
    // Words whole beat letters in order; among equals the newest.
    try std.testing.expectEqualStrings("fetch http://b/other", f.line(&e, "\x12fetch\r\r", &b));
    try std.testing.expect(f.wrote("search> fetch  ->  fetch http://b/other"));
    try std.testing.expect(!f.wrote("\x1b[J"));
    // Ctrl-R again: the next one.
    try std.testing.expectEqualStrings("fetch http://a/kernel8.img", f.line(&e, "\x12fetch\x12\r\r", &b));
    // The taken line is in the editor to be changed before it runs.
    try std.testing.expectEqualStrings("power restart now", f.line(&e, "\x12pwr\r now\r", &b));
    // Ctrl-G leaves with the line as it was.
    try std.testing.expectEqualStrings("typed", f.line(&e, "typed\x12fetch\x07\r", &b));
    // Nothing matches: Enter leaves with the line as it was.
    try std.testing.expectEqualStrings("", f.line(&e, "\x12zzzz\r\r", &b));
    try std.testing.expect(f.wrote("(nothing)"));
    // Backspace takes a letter of the query back.
    try std.testing.expectEqualStrings("update", f.line(&e, "\x12updx\x7f\r\r", &b));
}

test "ctrl-r on a terminal that answers: the matches listed under the prompt, cut to its width" {
    var f: Fake = .{};
    var e = f.editor();
    e.loadHistory("update\nfetch http://a/kernel8.img a-very-long-tail-that-would-wrap\nfetch http://b/other\n");
    var b: [max_line]u8 = undefined;
    // The terminal's answer (24 rows, 30 wide) arrives as keys do.
    const got = f.line(&e, "\x12\x1b[24;30Rfetch\x1b[B\r\r", &b);
    try std.testing.expectEqualStrings("fetch http://a/kernel8.img a-very-long-tail-that-would-wrap", got);
    try std.testing.expect(f.wrote("\x1b[999C\x1b[6n"));
    try std.testing.expectEqual(@as(usize, 30), e.cols);
    try std.testing.expect(f.wrote("> fetch http://b/other"));
    // Cut to 27 characters: no line of the list wraps.
    try std.testing.expect(f.wrote("  fetch http://a/kernel8.img \r"));
    try std.testing.expect(f.wrote("> fetch http://a/kernel8.img \x1b"));
    // Two lines listed, so back up two; and the list cleared on leaving.
    try std.testing.expect(f.wrote("\x1b[2A"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, f.out[0..f.n], "\r\n"), "a-very-long-tail-that-would-wrap\x1b[K"));
}

test "the same line many times in history is listed once" {
    var f: Fake = .{};
    var e = f.editor();
    e.loadHistory("update\nls\nupdate\nls\nupdate\n");
    var b: [max_line]u8 = undefined;
    _ = f.line(&e, "\x12\x07\r", &b);
    try std.testing.expectEqual(@as(usize, 2), e.n_shown);
}

test "word keys: Ctrl-W, Alt-Backspace, Alt-D, and moving by words" {
    var f: Fake = .{};
    var e = f.editor();
    var b: [max_line]u8 = undefined;
    // Ctrl-W cuts the word before the cursor and the spaces after it.
    try std.testing.expectEqualStrings("ls ", f.line(&e, "ls some/path  \x17\r", &b));
    // Alt-Backspace (Esc DEL) is the same.
    try std.testing.expectEqualStrings("cat ", f.line(&e, "cat a.txt\x1b\x7f\r", &b));
    // Alt-B twice, then Alt-D: the word under the cursor goes.
    try std.testing.expectEqualStrings("one  three", f.line(&e, "one two three\x1bb\x1bb\x1bd\r", &b));
    // Ctrl-Left (CSI 1;5D) to "two", Ctrl-Right (CSI 1;5C) to "three", insert.
    try std.testing.expectEqualStrings("one two Xthree", f.line(&e, "one two three\x1b[1;5D\x1b[1;5D\x1b[1;5CX\r", &b));
    // Alt-F from the start lands on the next word's start.
    try std.testing.expectEqualStrings("a Xb", f.line(&e, "a b\x01\x1bfX\r", &b));
}

test "cut to start and end, put back, delete under the cursor" {
    var f: Fake = .{};
    var e = f.editor();
    var b: [max_line]u8 = undefined;
    // Ctrl-U cuts only what is before the cursor.
    try std.testing.expectEqualStrings("world", f.line(&e, "hello world\x1b[D\x1b[D\x1b[D\x1b[D\x1b[D\x15\r", &b));
    // Ctrl-K cuts to the end; Ctrl-Y puts it back at the start.
    try std.testing.expectEqualStrings("worldhello ", f.line(&e, "hello world\x1bb\x0b\x01\x19\r", &b));
    // Ctrl-D deletes under the cursor; on an empty line it does nothing.
    try std.testing.expectEqualStrings("ab", f.line(&e, "axb\x1b[D\x1b[D\x04\r", &b));
    try std.testing.expectEqualStrings("", f.line(&e, "\x04\r", &b));
    // Ctrl-P / Ctrl-N walk the history.
    try std.testing.expectEqualStrings("ab", f.line(&e, "\x10\x10\x0e\r", &b));
}

test "a key's drawing is one write: the search list is not dozens" {
    const Count = struct {
        var writes: usize = 0;
        fn write(_: *anyopaque, _: []const u8) void {
            writes += 1;
        }
    };
    var f: Fake = .{};
    var e = f.editor();
    e.io.write = Count.write;
    e.loadHistory("fetch a\nfetch b\nfetch c\nfetch d\nfetch e\nfetch f\nfetch g\nfetch h\n");
    var b: [max_line]u8 = undefined;
    f.keys = "\x12\x1b[24;80Rf\r\r";
    f.at = 0;
    Count.writes = 0;
    _ = e.readLine(&b);
    // A write per key read (Fake gives one byte a read), never more.
    try std.testing.expect(Count.writes <= f.keys.len + 1);
}

test "the line by clusters: wide and combining text, moved over, deleted, and the cursor's cells" {
    var f: Fake = .{};
    var e = f.editor();
    var b: [max_line]u8 = undefined;
    // "a한e\u{301}b": Left twice crosses b, then é (two code points) whole.
    try std.testing.expectEqualStrings("a\xed\x95\x9cXe\xcc\x81b", f.line(&e, "a\xed\x95\x9ce\xcc\x81b\x1b[D\x1b[DX\r", &b));
    // Backspace takes é whole; then the wide 한, whose redraw backs up by
    // cells: the 1 cell of "b" after the cursor.
    try std.testing.expectEqualStrings("ab", f.line(&e, "a\xed\x95\x9ce\xcc\x81b\x1b[D\x7f\x7f\r", &b));
    try std.testing.expect(f.wrote("\r> ab\x1b[K\x1b[1D"));
    // Moving left over a wide character tells the terminal two cells.
    _ = f.line(&e, "\xe4\xbd\xa0\x1b[D\r", &b);
    try std.testing.expect(f.wrote("\x1b[2D"));
    // Inserting before a wide character redraws and backs up two cells.
    try std.testing.expectEqualStrings("x\xe4\xbd\xa0", f.line(&e, "\xe4\xbd\xa0\x01x\r", &b));
    try std.testing.expect(f.wrote("\r> x\xe4\xbd\xa0\x1b[K\x1b[2D"));
    // A flag (two regional indicators) and a family emoji: one step each.
    try std.testing.expectEqualStrings("Z\xf0\x9f\x87\xb0\xf0\x9f\x87\xb7", f.line(&e, "\xf0\x9f\x87\xb0\xf0\x9f\x87\xb7\x1b[DZ\r", &b));
    // Delete under the cursor takes the conjunct क्ष whole.
    try std.testing.expectEqualStrings("a", f.line(&e, "a\xe0\xa4\x95\xe0\xa5\x8d\xe0\xa4\xb7\x1b[D\x04\r", &b));
    // A character arriving in pieces is inserted once whole; a byte that
    // is not UTF-8 becomes U+FFFD.
    try std.testing.expectEqualStrings("\xef\xbf\xbdx", f.line(&e, "\xffx\r", &b));
    // Ctrl-W cuts a word of wide text; Ctrl-Y puts it back.
    try std.testing.expectEqualStrings("echo \xed\x95\x9c\xea\xb5\xad", f.line(&e, "echo \xed\x95\x9c\xea\xb5\xad\x17\x19\r", &b));
}

test "the search's list is cut by cells, and its cursor counts them" {
    var f: Fake = .{};
    var e = f.editor();
    e.loadHistory("echo \xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\n");
    var b: [max_line]u8 = undefined;
    // 23 cells across: 20 after "> ": "echo " is 5, then 7 syllables (14),
    // and the 8th would make 21.
    _ = f.line(&e, "\x12\x1b[24;23Recho\r\r", &b);
    try std.testing.expect(f.wrote("> echo \xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\xed\x95\x9c\xea\xb5\xad\xec\x96\xb4\xed\x95\x9c\x1b"));
    // The query "echo" (4) after "search> " (8): back to column 12.
    try std.testing.expect(f.wrote("\x1b[12C"));
}
