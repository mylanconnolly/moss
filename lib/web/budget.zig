//! A page's memory: the arenas of the page domain (`user/webpage.zig`),
//! which the host tools that stand in for it (`tools/wpt.zig`,
//! `tools/webshot.zig`) use too, so a page that fits on the host fits
//! the domain and a page that runs out on the host would on the board.
//! The arithmetic is DESIGN's "A page's memory, sized for the web".
//!
//! Each is a reserved static of the page domain (`usys.reserved`): not
//! charged at spawn, committed as it grows against every enclosing
//! account (`webhost.page_user_kb` and the units above it), and given
//! back at a navigation (DESIGN, "Committed memory"). A ceiling here is
//! address space; the page's account is the bound on what it holds.

/// The document heap: the bytes fetched, the tree, its strings, the
/// sheets parsed and kept for it.
pub const document: usize = 64 << 20;
/// The layout region: the layout stack (the whole cascade's styles and
/// box tree) from the top, and from the bottom the layout heap: the
/// incremental layouts' two arenas, the restyles' overlay, the damage
/// snapshots. Two layouts, the stack and three snapshots of a
/// 20,000-node page (DESIGN, "A page's memory map").
pub const layout: usize = 128 << 20;
/// The script engine's cells. 96 MB since 2026-12-19 (48 before): a
/// heavy site's comment page filled 48 with live cells, and a non-moving
/// heap past two thirds full spends more on collecting than on script
/// (DESIGN, "Script memory a comment thread holds"). 256 MB since
/// 2026-12-20: reserved, not charged, so the ceiling is address space
/// and the page's account is what bounds a script (DESIGN, "Committed
/// memory").
pub const script_cells: usize = 256 << 20;
/// The script engine's bookkeeping: shapes, atoms, code, the documents a
/// script makes and a frame's, and every compile's scratch.
pub const script_bookkeeping: usize = 96 << 20;
/// Decoded pictures at their drawn size near the view, and their files
/// (`web.picstore`): a 4K view covered edge to edge (31.6 MB) and room
/// near it.
pub const picture_store: usize = 40 << 20;
/// A picture's file and its decoder, reset per picture; between
/// pictures, a paint's layers (opacity, transforms, clip paths, filters)
/// in all but its top `kept_surfaces`, which keeps filtered surfaces from
/// one paint to the next (`web.paint.Surfaces`) until a picture wants
/// the whole of it.
pub const picture_scratch: usize = 16 << 20;
pub const kept_surfaces: usize = 4 << 20;
/// Rasterized glyphs, kept across navigations.
pub const glyphs: usize = 2 << 20;
/// The parsed user-agent sheet.
pub const ua_sheet: usize = 512 << 10;

pub const arenas: usize = document + layout + script_cells + script_bookkeeping + picture_store + picture_scratch + glyphs + ua_sheet;
