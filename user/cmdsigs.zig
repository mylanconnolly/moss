//! Every command family, under one roof, for a host tool that reads
//! their signature tables (tools/cmdref.zig keeps the command
//! reference by them). One file because the families import one
//! another, and a file belongs to one module. No program is built
//! from this.

pub const shellsigs = @import("shellsigs.zig");
pub const fscmds = @import("fscmds.zig");
pub const syscmds = @import("syscmds.zig");
pub const workcmds = @import("workcmds.zig");
pub const netcmds = @import("netcmds.zig");
pub const tlscmds = @import("tlscmds.zig");
pub const httpcmds = @import("httpcmds.zig");
pub const fabcmds = @import("fabcmds.zig");
pub const webcmds = @import("webcmds.zig");
pub const webrender = @import("webrender.zig");
pub const jscmds = @import("jscmds.zig");
pub const guicmds = @import("guicmds.zig");
pub const pickcmds = @import("pickcmds.zig");
pub const helpcmds = @import("helpcmds.zig");
pub const sesscmds = @import("sesscmds.zig");
pub const acctcmds = @import("acctcmds.zig");
pub const calccmds = @import("calccmds.zig");
pub const urlcmds = @import("urlcmds.zig");
pub const confcmds = @import("confcmds.zig");
pub const localecmds = @import("localecmds.zig");
pub const keyboardcmds = @import("keyboardcmds.zig");
pub const noticecmds = @import("noticecmds.zig");
pub const sitecmds = @import("sitecmds.zig");
