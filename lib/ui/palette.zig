//! The palette: a GUI's look is a set of SEMANTIC tokens, not scattered
//! literals, so the same widget code renders every theme. The tokens are
//! resolved from three composable appearance axes — theme dark/light,
//! contrast normal/high, colours default/colourblind-safe — that the
//! settings layer serves system-wide (fontsvc's appearance flags; the
//! frame maps the wire's enums to these at its boundary). Colours are
//! 0x00RRGGBB (XRGB, read straight by a screendump).
const std = @import("std");

pub const Theme = enum(u8) { dark = 0, light = 1 };
pub const Contrast = enum(u8) { normal = 0, high = 1 };
pub const ColorMode = enum(u8) { default = 0, cb_safe = 1 };

pub const Palette = struct {
    bg: u32, // the window ground
    desktop: u32, // the compositor's ground behind every window
    surface: u32, // an elevated area (titlebar, cards)
    surface_hi: u32, // a raised element's fill (a default button)
    text: u32, // body text
    text_muted: u32, // secondary text (field labels, hints)
    title: u32, // the title / strong heading
    border: u32, // element outlines, the titlebar rule
    window_border: u32, // neutral active-window outline
    focus: u32, // the focus ring (never the only cue — focus also lifts)
    primary: u32, // the primary action's fill
    primary_ink: u32, // text on `primary`
    danger: u32, // a destructive action's fill
    danger_ink: u32, // text on `danger`
    field_bg: u32, // an inset text field
    // Source text, by what each stretch is (lib/syntax.zig names the
    // classes): each is body text on `bg`, so each meets the body-text
    // bar there (the test below), and none is `primary`'s, so a
    // selection (primary_ink on primary) reads over any of them.
    syn_comment: u32,
    syn_string: u32, // strings and their text
    syn_number: u32,
    syn_keyword: u32,
    syn_variable: u32, // `$name`, and a name a `let` binds
    syn_operator: u32, // operators, brackets, `${ }`
    syn_name: u32, // a command, a function a `def` names, a record key
    // A problem in source text: the underline under it and the gutter
    // mark beside it (filled for an error, hollow for a warning, so the
    // shape says which as well as the colour). Marks, not text: 3:1
    // against `bg` (WCAG's bar for a graphic), and neither is `primary`
    // or `focus`, so a problem never reads as the selection or the caret.
    diag_err: u32,
    diag_warn: u32,
    border_w: usize, // outline thickness (thicker at high contrast)
    focus_w: usize, // focus-ring thickness
};

/// Scale each RGB channel of an XRGB colour by num/den (clamped) — for a
/// raised element's highlight (>1) and shade (<1) edges, so buttons read
/// with a little depth without a gradient.
pub fn shade(c: u32, num: u32, den: u32) u32 {
    const r: u32 = @min(((c >> 16) & 0xff) * num / den, 255);
    const g: u32 = @min(((c >> 8) & 0xff) * num / den, 255);
    const b: u32 = @min((c & 0xff) * num / den, 255);
    return (r << 16) | (g << 8) | b;
}

pub fn resolve(theme: Theme, contrast: Contrast, cmode: ColorMode) Palette {
    // Semantic accent/danger: a normal set, or the Okabe-Ito colourblind-
    // safe set (blue vs vermillion, distinguishable across common CVDs —
    // no red/green cue). Meaning is never carried by colour alone; the
    // labels and the raised shape say what a control is too.
    const cb = cmode == .cb_safe;
    var p: Palette = switch (theme) {
        .dark => .{
            .bg = 0x17191d,
            .desktop = 0x202830, // the slate the desktop has always worn
            .surface = 0x22252a,
            .surface_hi = 0x30343b,
            .text = 0xe6e9f0,
            .text_muted = 0xa9afb9,
            .title = 0xf0f3fa,
            .border = 0x3b4049,
            .window_border = 0x565c66,
            .focus = if (cb) 0x56b4e9 else 0x5aa2ff,
            .primary = if (cb) 0x0072b2 else 0x3d7dff,
            .primary_ink = 0xffffff,
            .danger = if (cb) 0xd55e00 else 0xe5484d,
            .danger_ink = 0xffffff,
            .field_bg = 0x1b1e23,
            .syn_comment = 0x8b94a3,
            .syn_string = 0x98c379,
            .syn_number = 0xe0a370,
            .syn_keyword = 0xc993f0,
            .syn_variable = 0xe5c07b,
            .syn_operator = 0x56c1cc,
            .syn_name = 0x6cb6ff,
            .diag_err = if (cb) 0xff8a3d else 0xff6b6b,
            .diag_warn = if (cb) 0xf0e442 else 0xe6b422,
            .border_w = 1,
            .focus_w = 3,
        },
        .light => .{
            .bg = 0xf3f3f1,
            .desktop = 0xd6dae0,
            .surface = 0xffffff,
            .surface_hi = 0xedeef0,
            .text = 0x1a1f2b,
            .text_muted = 0x5c6577,
            .title = 0x17191d,
            .border = 0xd3d5d9,
            .window_border = 0xaeb2b9,
            .focus = if (cb) 0x0072b2 else 0x2563eb,
            .primary = if (cb) 0x0072b2 else 0x2563eb,
            .primary_ink = 0xffffff,
            .danger = if (cb) 0xd55e00 else 0xdc2626,
            .danger_ink = 0xffffff,
            .field_bg = 0xffffff,
            .syn_comment = 0x5f6878,
            .syn_string = 0x2f6f1f,
            .syn_number = 0x9a4a00,
            .syn_keyword = 0x7a2fa8,
            .syn_variable = 0x8a5a00,
            .syn_operator = 0x0f6f78,
            .syn_name = 0x1d4fc4,
            .diag_err = if (cb) 0xb34400 else 0xc8221e,
            .diag_warn = if (cb) 0x7d6a00 else 0x946200,
            .border_w = 1,
            .focus_w = 3,
        },
    };
    // High contrast: push ground and ink to the extremes, bolden the
    // outlines and the focus ring, and keep the accents bright and pure.
    if (contrast == .high) {
        const dark = theme == .dark;
        p.bg = if (dark) 0x000000 else 0xffffff;
        p.desktop = p.bg;
        p.surface = p.bg;
        p.surface_hi = p.bg;
        p.field_bg = p.bg;
        p.text = if (dark) 0xffffff else 0x000000;
        p.text_muted = p.text;
        p.title = p.text;
        p.border = p.text;
        p.window_border = p.text;
        p.focus = if (dark) 0xffff00 else 0x0000ff;
        p.primary = if (cb) 0x009e73 else (if (dark) 0x2ea3ff else 0x0000cc);
        p.primary_ink = if (dark) 0x000000 else 0xffffff;
        p.danger = if (cb) 0xd55e00 else (if (dark) 0xff5b5b else 0xcc0000);
        p.danger_ink = if (dark) 0x000000 else 0xffffff;
        // Source colours at the extremes too: AAA (7:1) on the ground.
        p.syn_comment = if (dark) 0xc8c8c8 else 0x3c3c3c;
        p.syn_string = if (dark) 0x7dff7d else 0x005a00;
        p.syn_number = if (dark) 0xffb070 else 0x7a3300;
        p.syn_keyword = if (dark) 0xff8cff else 0x6a00a0;
        p.syn_variable = if (dark) 0xffff66 else 0x5c4400;
        p.syn_operator = if (dark) 0x66ffff else 0x005560;
        p.syn_name = if (dark) 0x8cc8ff else 0x0000c0;
        p.diag_err = if (cb) (if (dark) 0xff7b29 else 0xa33a00) else (if (dark) 0xff4d4d else 0xc00000);
        p.diag_warn = if (cb) (if (dark) 0xf0e442 else 0x6b5a00) else (if (dark) 0xffb000 else 0x7a5000);
        p.border_w = 2;
        p.focus_w = 5;
    }
    return p;
}

/// The palette a window's title row wears while the window is not in
/// front: what the frame did to its title (muted ink) done to every ink a
/// header's widgets paint with, so a background window's tabs, path and
/// fields read as inactive as its grey dots. The fills stay (a selected
/// tab keeps its pill, a field its well) and the accent underline turns
/// the outline colour, so what is selected is still told apart, by shape
/// rather than colour; nothing in the row says "the keyboard is here".
pub fn unfocused(p: Palette) Palette {
    var q = p;
    q.text = p.text_muted;
    q.title = p.text_muted;
    q.focus = p.border;
    return q;
}

test "an unfocused header mutes its ink and keeps the selection's shape" {
    inline for (.{ Theme.dark, Theme.light }) |theme| {
        inline for (.{ Contrast.normal, Contrast.high }) |contrast| {
            const p = resolve(theme, contrast, .default);
            const q = unfocused(p);
            try std.testing.expectEqual(p.text_muted, q.text);
            try std.testing.expectEqual(p.text_muted, q.title);
            // The muted title already met this bar on the title row.
            try std.testing.expect(contrast100(q.text, q.surface) >= 450);
            // The selected tab's underline is still a mark on the row.
            try std.testing.expect(q.focus != q.surface);
            try std.testing.expectEqual(p.surface_hi, q.surface_hi);
        }
    }
}

/// Perceived luminance, 0..255, for contrast checks.
fn luma(c: u32) u32 {
    return (((c >> 16) & 0xff) * 299 + ((c >> 8) & 0xff) * 587 + (c & 0xff) * 114) / 1000;
}

test "every palette keeps ink legible on its grounds and high contrast at the extremes" {
    inline for (.{ Theme.dark, Theme.light }) |theme| {
        inline for (.{ Contrast.normal, Contrast.high }) |contrast| {
            inline for (.{ ColorMode.default, ColorMode.cb_safe }) |cmode| {
                const p = resolve(theme, contrast, cmode);
                const d = @max(luma(p.text), luma(p.bg)) - @min(luma(p.text), luma(p.bg));
                try std.testing.expect(d >= 150); // body text over the ground
                const pd = @max(luma(p.primary_ink), luma(p.primary)) - @min(luma(p.primary_ink), luma(p.primary));
                try std.testing.expect(pd >= 90); // a label on the primary fill
                try std.testing.expect(p.focus != p.bg and p.border != p.bg);
                // The desktop ground sits a step away from the window ground
                // so a window's edge reads; at high contrast both are the extreme.
                if (contrast == .high) try std.testing.expectEqual(p.bg, p.desktop) else try std.testing.expect(p.desktop != p.bg);
                if (contrast == .high) {
                    try std.testing.expect(p.bg == 0 or p.bg == 0xffffff);
                    try std.testing.expect(p.border_w > resolve(theme, .normal, cmode).border_w);
                    try std.testing.expect(p.focus_w > resolve(theme, .normal, cmode).focus_w);
                }
            }
        }
    }
}

/// WCAG 2's contrast ratio, ×100 (450 is AA body text, 700 AAA), from
/// the sRGB relative luminance.
pub fn contrast100(a: u32, b: u32) u32 {
    const la = relLum(a);
    const lb = relLum(b);
    return @intFromFloat((@max(la, lb) + 0.05) / (@min(la, lb) + 0.05) * 100.0);
}

fn relLum(c: u32) f64 {
    var sum: f64 = 0;
    for ([_]u5{ 16, 8, 0 }, [_]f64{ 0.2126, 0.7152, 0.0722 }) |shift, weight| {
        const v = @as(f64, @floatFromInt((c >> shift) & 0xff)) / 255.0;
        sum += weight * (if (v <= 0.03928) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4));
    }
    return sum;
}

test "source colours are body text: legible on the ground, apart from each other and the selection" {
    inline for (.{ Theme.dark, Theme.light }) |theme| {
        inline for (.{ Contrast.normal, Contrast.high }) |contrast| {
            inline for (.{ ColorMode.default, ColorMode.cb_safe }) |cmode| {
                const p = resolve(theme, contrast, cmode);
                const inks = [_]u32{ p.text, p.syn_comment, p.syn_string, p.syn_number, p.syn_keyword, p.syn_variable, p.syn_operator, p.syn_name };
                for (inks, 0..) |ink, i| {
                    // AA (4.5:1) at normal contrast, AAA (7:1) at high;
                    // and the luma step the palette holds a label to.
                    try std.testing.expect(contrast100(ink, p.bg) >= if (contrast == .high) @as(u32, 700) else 450);
                    const d = @max(luma(ink), luma(p.bg)) - @min(luma(ink), luma(p.bg));
                    try std.testing.expect(d >= if (contrast == .high) @as(u32, 150) else 120);
                    for (inks[i + 1 ..]) |other| try std.testing.expect(other != ink);
                    try std.testing.expect(ink != p.primary);
                }
            }
        }
    }
    try std.testing.expectEqual(@as(u32, 2100), contrast100(0x000000, 0xffffff));
}

test "problem marks: legible as marks on the ground, apart from the selection, the caret and each other" {
    inline for (.{ Theme.dark, Theme.light }) |theme| {
        inline for (.{ Contrast.normal, Contrast.high }) |contrast| {
            inline for (.{ ColorMode.default, ColorMode.cb_safe }) |cmode| {
                const p = resolve(theme, contrast, cmode);
                for ([_]u32{ p.diag_err, p.diag_warn }) |ink| {
                    // WCAG's 3:1 for a graphic that carries meaning, on the
                    // window ground and on the gutter's surface.
                    try std.testing.expect(contrast100(ink, p.bg) >= 300);
                    try std.testing.expect(contrast100(ink, p.surface) >= 300);
                    try std.testing.expect(ink != p.primary and ink != p.focus and ink != p.bg);
                }
                try std.testing.expect(p.diag_err != p.diag_warn);
            }
        }
    }
}

test "colourblind-safe accents avoid a red/green cue and shade clamps" {
    const p = resolve(.dark, .normal, .cb_safe);
    try std.testing.expect(p.primary != resolve(.dark, .normal, .default).primary);
    try std.testing.expectEqual(@as(u32, 0xffffff), shade(0xffffff, 3, 2));
    try std.testing.expectEqual(@as(u32, 0x7f4020), shade(0xff8040, 1, 2));
}
