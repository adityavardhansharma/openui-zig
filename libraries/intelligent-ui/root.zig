//! The Intelligent UI library: the LibrarySpec shared by the official OpenUI clients,
//! embedded, plus the Zig implementations of its functions.

const std = @import("std");
const openui = @import("openui");

/// The LibrarySpec document (library.json).
pub const spec_json = @embedFile("library.json");

/// Loads the library and registers the functions implemented in Zig.
pub fn load(gpa: std.mem.Allocator) !openui.library.Library {
    var lib = try openui.library.Library.fromSpecJson(gpa, spec_json);
    errdefer lib.deinit();
    try @import("functions.zig").register(&lib);
    return lib;
}

test {
    std.testing.refAllDecls(@This());
}
