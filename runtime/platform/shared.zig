//! Helpers shared by more than one platform file, so posix-family
//! platforms don't copy-paste each other. Only platform/*.zig may import
//! this — it is not part of the dispatcher's public surface.

pub fn posixSoName(comptime base: []const u8) []const u8 {
    return "lib" ++ base ++ ".so";
}
