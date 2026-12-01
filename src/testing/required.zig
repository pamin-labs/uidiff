//! Fails a filtered gate runner in which a filter selected none of the tests it names.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("required_test_options");
const filters = options.filters;

fn selects(filter: []const u8) bool {
    for (builtin.test_functions) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".test." ++ options.selection)) continue;
        if (std.mem.indexOf(u8, entry.name, filter) != null) return true;
    }
    return false;
}

// The name build.zig passes as options.selection.
test "required test selection" {
    for (filters) |filter| {
        if (!selects(filter)) return error.NoSelectedTests;
    }
}
