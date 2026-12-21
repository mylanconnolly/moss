//! The picture viewer's image: the script runner (`mshrun`), built
//! again with a region for a picture's pixels.
//!
//! A decoded picture is four bytes a pixel: a twelve-megapixel
//! photograph is 48 MB, where a script has one megabyte for its
//! values. The region is this image's own (`guipicture` takes it from
//! the root file), so the one program that shows pictures pays for
//! it, lazily and against its own budget, and no other script does.
//! Everything else is the runner: the app is `scripts/pictures.msh`.
const runner = @import("mshrun.zig");

pub const runner_image_name = "pictures";
/// The file as it arrived (at most half of this), the decoder's work
/// and the picture, and a window's worth of pixels to draw from: room
/// for a photograph of twelve megapixels or so. Reserved address space
/// (`guipicture.zig`): the viewer commits what the picture it shows
/// needs, against the session's budget, and gives it back for the next
/// (charged whole at spawn until 2026-12-20). A picture that does not
/// fit, or whose memory is refused, is refused in words.
pub const picture_region_bytes: usize = 72 << 20;

pub const panic = runner.panic;

comptime {
    _ = runner;
}
